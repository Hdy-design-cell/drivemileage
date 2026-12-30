import { geoLocationManager } from '@kit.LocationKit';
import { DistanceUtil } from '../utils/DistanceUtil';
import { DbHelper, DriveRecord } from '../common/DbHelper';
import { common, abilityAccessCtrl, wantAgent, WantAgent } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { systemShare } from '@kit.ShareKit';
import { util } from '@kit.ArkTS';

interface ExportRecord {
  startTime: number;
  endTime: number;
  distance: number;
  date: string;
  name: string;
  drivingDuration: number;
  segments: string;
  segDistances: string;
  label: string;
  distanceOriginal: number;
  manualDistance: boolean;
  fuelActual: number;
  fuelPer100Override: number;
}

interface ExportPayload {
  app: string;
  version: string;
  exportedAt: string;
  count: number;
  records: ExportRecord[];
}

interface ValidSegment {
  seg: number[];
  dist: number;
  noDist: boolean; // 该段无位移（停车/弱信号），里程为 0
}

interface OnboardingStep {
  title: string;
  desc: string;
  tab: number;
}

@Entry
@Component
struct Index {
  @State currentTab: number = 0;
  @State currentDistance: number = 0;
  // 三态：0=空闲 1=行驶中 2=已暂停
  @State driveStatus: number = 0;
  @State dayTotal: number = 0;
  @State weekTotal: number = 0;
  @State monthTotal: number = 0;
  @State yearTotal: number = 0;
  @State recordList: DriveRecord[] = [];
  // 定位信息显示
  @State debugLocation: string = '正在获取定位...';
  @State debugCoord: string = '';
  // 实时速度 km/h
  @State currentSpeed: number = 0;
  // 统计汇总
  @State overallDistance: number = 0;
  @State overallCount: number = 0;
  @State overallAvg: number = 0;
  // 重命名编辑状态
  @State editingId: number = -1;
  @State editName: string = '';
  // 详情卡片内的改名编辑态（独立于列表内联编辑，避免双份渲染）
  @State detailEditing: boolean = false;
  // 详情里程修正编辑态
  @State editDistance: string = '';
  @State detailDistanceEditing: boolean = false;
  // 详情单条油耗编辑态
  @State editFuelActual: string = '';
  @State editOverride: string = '';
  @State detailFuelEditing: boolean = false;
  // 油耗批量套用：勾选记录 id 列表
  @State selectedFuelIds: number[] = [];
  // 历史页筛选标签
  @State filterLabel: string = '全部';
  // 结束行程后待分类的临时记录，选完标签再落库
  @State pendingRecord: DriveRecord | null = null;
  // 历史条目正在编辑的标签 id，-1 表示无
  @State editingLabelId: number = -1;
  // 当前查看详情的记录，null 表示详情关闭
  @State detailRecord: DriveRecord | null = null;
  // 说明书与新手教程覆盖层状态
  @State showManual: boolean = false;
  @State showOnboarding: boolean = false;
  @State onStep: number = 0;
  // 油耗参数：百公里油耗 L/100km，可在说明书内修改
  @State fuelPer100: number = 8;
  @State showSettings: boolean = false;
  @State fuelInput: string = '8';
  // 标签选项（固定四种，覆盖通勤/健身/自驾/其他场景）
  private readonly labelList: string[] = ['通勤', '健身', '自驾', '其他'];

  // 新手教程分步内容
  private readonly onboardingSteps: OnboardingStep[] = [
    { title: '开始行程', desc: '点中间大圆按钮开始记录里程；行程中可暂停、继续，结束后选一个行程类型保存。', tab: 0 },
    { title: '里程统计', desc: '这里汇总总里程、次数和平均每次里程，也能查看今日、本周、本月、本年以及各分类的累计。', tab: 1 },
    { title: '历史与备份', desc: '每条行程都能查看、重命名、分类或删除。需要换机或重装时，先导出 CSV 和 JSON 备份，再在新设备导入恢复，重复记录会自动跳过。', tab: 2 }
  ];

  private lastLocation: geoLocationManager.Location | null = null;
  private locationCallback: Callback<geoLocationManager.Location> | null = null;
  private lastLocTime: number = 0;
  // 是否已拿到可用于计程的定位
  private hasValidLocation: boolean = false;
  // 定位超时降级定时器
  private weakSignalTimer: number = -1;
  private startTime: number = 0;
  // 暂停计时：累计暂停总时长 + 当前暂停开始时刻
  private totalPausedTime: number = 0;
  private pauseStartTime: number = 0;
  // 分段时间记录：每一段 [开始时间戳, 结束时间戳]，结束为0表示正在进行中
  private segments: number[][] = [];
  // 分段里程记录：每一段开了多少公里
  private segDistances: number[] = [];
  private segmentStartDistance: number = 0; // 当前段开始时的累计里程

  aboutToAppear() {
    const context = getContext(this) as common.UIAbilityContext;
    // 先等数据库初始化完成，再查询统计与历史，避免冷启动时序竞争导致汇总归零
    DbHelper.init(context).then(() => {
      this.loadStatistics();
      this.loadHistory();
    }).catch((err: Error) => {
      console.error('数据库初始化失败: ' + err.message);
    });
    // 隐私政策已通过平台隐私托管服务展示（AGC后台配置），无需自建弹窗
    this.requestPermission();
    this.preheatGps();
    this.checkDriveState();
    this.checkOnboarding();
    this.loadSettings();
  }

  // ===== 行程存档：防止App被杀后里程丢失 =====
  private async saveDriveState() {
    try {
      const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'drive_state_store');
      const state: string = JSON.stringify({
        driveStatus: this.driveStatus,
        currentDistance: this.currentDistance,
        startTime: this.startTime,
        totalPausedTime: this.totalPausedTime,
        pauseStartTime: this.pauseStartTime,
        segments: this.segments,
        segDistances: this.segDistances,
        segmentStartDistance: this.segmentStartDistance
      });
      pref.putSync('driveState', state);
      await pref.flush();
    } catch (err) {
      console.error('保存行程存档失败: ' + JSON.stringify(err));
    }
  }

  private async clearDriveState() {
    try {
      const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'drive_state_store');
      pref.deleteSync('driveState');
      await pref.flush();
    } catch (err) {
      console.error('清除行程存档失败: ' + JSON.stringify(err));
    }
  }

  // 启动时检查有没有未完成的行程存档
  private async checkDriveState() {
    try {
      const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'drive_state_store');
      const stateStr: string = pref.getSync('driveState', '') as string;
      if (stateStr.length === 0) {
        return;
      }
      const state: Record<string, Object> = JSON.parse(stateStr);
      this.getUIContext().getPromptAction().showDialog({
        title: '恢复行程',
        message: '检测到上次有未结束的行程（' + (state['currentDistance'] as number).toFixed(2) + ' 公里），是否恢复继续计程？',
        buttons: [
          { text: '放弃', color: '#999999' },
          { text: '恢复', color: '#007DFF' }
        ]
      }).then((result) => {
        if (result.index === 1) {
          this.restoreDriveState(state);
        } else {
          this.clearDriveState();
        }
      });
    } catch (err) {
      console.error('读取行程存档失败: ' + JSON.stringify(err));
    }
  }

  // 恢复行程状态
  private restoreDriveState(state: Record<string, Object>) {
    this.driveStatus = state['driveStatus'] as number;
    this.currentDistance = state['currentDistance'] as number;
    this.startTime = state['startTime'] as number;
    this.totalPausedTime = state['totalPausedTime'] as number;
    this.pauseStartTime = state['pauseStartTime'] as number;
    this.segments = state['segments'] as number[][];
    this.segDistances = state['segDistances'] as number[];
    this.segmentStartDistance = state['segmentStartDistance'] as number;
    this.lastLocation = null;
    if (this.driveStatus === 1) {
      // 上次是行驶中被杀，重新启动定位继续计
      this.debugLocation = '正在恢复定位...';
      this.resumeLocationUpdates();
      this.startBackgroundRunning();
      // 定位超时降级：60秒没拿到有效定位就提示计时模式
      const self = this;
      if (this.weakSignalTimer !== -1) {
        clearTimeout(this.weakSignalTimer);
        this.weakSignalTimer = -1;
      }
      this.weakSignalTimer = setTimeout(() => {
        if (self.driveStatus === 1 && !self.hasValidLocation) {
          self.getUIContext().getPromptAction().showToast({ message: '定位信号弱，已进入计时模式，信号恢复后自动计里程' });
          self.debugLocation = '定位信号弱，计时中，信号恢复后自动计里程';
        }
      }, 60000);
    } else if (this.driveStatus === 2) {
      this.debugLocation = '已暂停，点击继续恢复计程';
    }
  }

  // 重新启动定位回调（恢复存档用）
  private resumeLocationUpdates() {
    const request: geoLocationManager.LocationRequest = {
      priority: geoLocationManager.LocationRequestPriority.ACCURACY,
      scenario: geoLocationManager.LocationRequestScenario.NAVIGATION,
      timeInterval: 1,
      distanceInterval: 0,
      maxAccuracy: 0
    };
    const callback: Callback<geoLocationManager.Location> = this.buildLocationCallback();
    this.locationCallback = callback;
    try {
      geoLocationManager.on('locationChange', request, callback);
    } catch (err) {
      this.driveStatus = 0;
      this.getUIContext().getPromptAction().showToast({ message: '恢复定位失败，请重新开始行程' });
    }
  }

  // 公共定位回调：断网/弱信号也能用（GPS冷启动时先做锚点，精度≤200米即计程），并计算实时速度
  private buildLocationCallback(): Callback<geoLocationManager.Location> {
    const self = this;
    const callback: Callback<geoLocationManager.Location> = (location: geoLocationManager.Location): void => {
      const nowTs: number = Date.now();
      const acc: number = location.accuracy;
      self.debugLocation = `定位精度 ${acc.toFixed(0)} 米 · ${self.formatAccuracy(acc)}`;
      self.debugCoord = `${location.latitude.toFixed(6)}, ${location.longitude.toFixed(6)}`;
      // 精度超过200米不参与计程，避免漂移乱跳（断网时GPS冷启动精度会逐步收敛）
      if (acc > 200) {
        return;
      }
      self.hasValidLocation = true;
      if (self.lastLocation) {
        const dist: number = DistanceUtil.calculateDistance(
          self.lastLocation.latitude,
          self.lastLocation.longitude,
          location.latitude,
          location.longitude
        );
        if (dist > 0.001) {
          self.currentDistance = Math.round((self.currentDistance + dist) * 1000) / 1000;
          self.saveDriveState();
        }
        // 实时速度：距离 / 时间
        const dtMs: number = nowTs - self.lastLocTime;
        if (dtMs > 1000 && dtMs < 60000) {
          const speed: number = dist / (dtMs / 3600000);
          if (speed >= 0 && speed <= 220) {
            self.currentSpeed = Math.round(speed * 10) / 10;
          }
        }
      } else {
        // 第一个有效定位点作为计程锚点
        self.debugLocation = `已定位（精度${acc.toFixed(0)}米），开始计程`;
      }
      self.lastLocation = location;
      self.lastLocTime = nowTs;
    };
    return callback;
  }

  private async requestPermission() {
    const context = getContext(this) as common.UIAbilityContext;
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    try {
      await atManager.requestPermissionsFromUser(context, [
        'ohos.permission.APPROXIMATELY_LOCATION',
        'ohos.permission.LOCATION'
      ]);
    } catch (err) {
      console.error('权限申请失败: ' + JSON.stringify(err));
    }
  }

  private preheatGps() {
    const request: geoLocationManager.LocationRequest = {
      priority: geoLocationManager.LocationRequestPriority.ACCURACY,
      scenario: geoLocationManager.LocationRequestScenario.NAVIGATION,
      timeInterval: 1,
      distanceInterval: 0,
      maxAccuracy: 0
    };
    geoLocationManager.getCurrentLocation(request).then((location: geoLocationManager.Location): void => {
      console.info('GPS预热完成: ' + location.latitude + ',' + location.longitude);
      this.debugLocation = '定位已就绪，说走就走';
    }).catch((err: Error): void => {
      console.error('GPS预热失败: ' + JSON.stringify(err));
    });
  }

  private formatAccuracy(accuracy: number): string {
    if (accuracy <= 10) {
      return '信号极佳';
    } else if (accuracy <= 30) {
      return '信号良好';
    } else if (accuracy <= 100) {
      return '信号一般';
    } else {
      return '信号较弱';
    }
  }

  private async startBackgroundRunning() {
    try {
      const wantAgentInfo: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: 'com.hou.drivemileage',
          abilityName: 'EntryAbility'
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0
      };
      const wantAgentObj: WantAgent = await wantAgent.getWantAgent(wantAgentInfo);
      await backgroundTaskManager.startBackgroundRunning(
        getContext(this),
        backgroundTaskManager.BackgroundMode.LOCATION,
        wantAgentObj
      );
      console.info('后台定位任务已启动');
      this.getUIContext().getPromptAction().showToast({ message: '后台定位已开启，切后台也能计里程' });
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      console.error('后台定位任务申请失败: ' + JSON.stringify(err));
      this.getUIContext().getPromptAction().showToast({ message: `后台定位开启失败，错误码 ${e.code}` });
    }
  }

  private async stopBackgroundRunning() {
    try {
      await backgroundTaskManager.stopBackgroundRunning(getContext(this));
      console.info('后台定位任务已停止');
    } catch (err) {
      console.error('后台定位任务停止失败: ' + JSON.stringify(err));
    }
  }

  // 开始行程
  private async startDrive() {
    const atManager = abilityAccessCtrl.createAtManager();
    const context = this.getUIContext().getHostContext();
    try {
      await atManager.requestPermissionsFromUser(context, [
        'ohos.permission.APPROXIMATELY_LOCATION',
        'ohos.permission.LOCATION'
      ]);
    } catch (err) {
      this.getUIContext().getPromptAction().showToast({ message: '权限申请失败，请重试' });
      return;
    }

    this.currentDistance = 0;
    this.currentSpeed = 0;
    this.lastLocation = null;
    this.lastLocTime = 0;
    this.hasValidLocation = false;
    this.startTime = Date.now();
    this.totalPausedTime = 0; // 重置暂停累计
    this.segments = [[this.startTime, 0]]; // 第一段开始，结束时间待定
    this.segDistances = [];
    this.segmentStartDistance = 0;
    this.driveStatus = 1; // 行驶中
    this.debugLocation = '行程已开始，正在搜索卫星定位...';
    this.debugCoord = '';

    const request: geoLocationManager.LocationRequest = {
      priority: geoLocationManager.LocationRequestPriority.ACCURACY,
      scenario: geoLocationManager.LocationRequestScenario.NAVIGATION,
      timeInterval: 1,
      distanceInterval: 0,
      maxAccuracy: 0
    };

    const self = this;
    const callback: Callback<geoLocationManager.Location> = this.buildLocationCallback();
    this.locationCallback = callback;
    try {
      geoLocationManager.on('locationChange', request, callback);
    } catch (err) {
      this.driveStatus = 0;
      this.getUIContext().getPromptAction().showToast({ message: '需要位置权限才能记录里程，请在设置中开启' });
      return;
    }

    this.startBackgroundRunning();

    // 定位超时降级：60秒内没拿到有效定位，提示已进入计时模式（断网/室内也能正常使用）
    if (this.weakSignalTimer !== -1) {
      clearTimeout(this.weakSignalTimer);
      this.weakSignalTimer = -1;
    }
    this.weakSignalTimer = setTimeout(() => {
      if (self.driveStatus === 1 && !self.hasValidLocation) {
        self.getUIContext().getPromptAction().showToast({ message: '定位信号弱，已进入计时模式，信号恢复后自动计里程' });
        self.debugLocation = '定位信号弱，计时中，信号恢复后自动计里程';
      }
    }, 60000);
  }

  // 暂停行程：关GPS、计时暂停
  private pauseDrive() {
    if (this.locationCallback) {
      geoLocationManager.off('locationChange', this.locationCallback);
      this.locationCallback = null;
    }
    if (this.weakSignalTimer !== -1) {
      clearTimeout(this.weakSignalTimer);
      this.weakSignalTimer = -1;
    }
    this.currentSpeed = 0;
    this.pauseStartTime = Date.now();
    // 闭合当前行驶段
    if (this.segments.length > 0) {
      this.segments[this.segments.length - 1][1] = this.pauseStartTime;
    }
    // 记录这段里程
    this.segDistances.push(Math.round((this.currentDistance - this.segmentStartDistance) * 1000) / 1000);
    this.driveStatus = 2; // 已暂停
    this.debugLocation = '已暂停，点击继续恢复计程';
    this.getUIContext().getPromptAction().showToast({ message: '行程已暂停' });
    this.saveDriveState();
  }

  // 继续行程：重新开GPS、恢复累计
  private resumeDrive() {
    // 累计这次暂停的时长
    this.totalPausedTime += Date.now() - this.pauseStartTime;
    // 新开一段行驶
    this.segments.push([Date.now(), 0]);
    this.segmentStartDistance = this.currentDistance; // 记录新一段的里程起点
    // 清空上一个点，避免暂停前后位置漂移误算里程
    this.lastLocation = null;
    this.lastLocTime = 0;
    this.hasValidLocation = false;
    this.currentSpeed = 0;
    this.debugLocation = '正在恢复定位...';

    const request: geoLocationManager.LocationRequest = {
      priority: geoLocationManager.LocationRequestPriority.ACCURACY,
      scenario: geoLocationManager.LocationRequestScenario.NAVIGATION,
      timeInterval: 1,
      distanceInterval: 0,
      maxAccuracy: 0
    };

    const self = this;
    const callback: Callback<geoLocationManager.Location> = this.buildLocationCallback();
    this.locationCallback = callback;
    geoLocationManager.on('locationChange', request, callback);
    this.driveStatus = 1; // 恢复行驶中
    this.getUIContext().getPromptAction().showToast({ message: '继续计程' });
    this.saveDriveState();

    // 恢复后同样做定位超时降级
    if (this.weakSignalTimer !== -1) {
      clearTimeout(this.weakSignalTimer);
      this.weakSignalTimer = -1;
    }
    this.weakSignalTimer = setTimeout(() => {
      if (self.driveStatus === 1 && !self.hasValidLocation) {
        self.getUIContext().getPromptAction().showToast({ message: '定位信号弱，已进入计时模式，信号恢复后自动计里程' });
        self.debugLocation = '定位信号弱，计时中，信号恢复后自动计里程';
      }
    }, 60000);
  }

  // 结束行程并保存
  private async endDrive() {
    // 如果当前是暂停状态，先把这次暂停时间累计进去
    if (this.driveStatus === 2) {
      this.totalPausedTime += Date.now() - this.pauseStartTime;
    } else if (this.segments.length > 0 && this.segments[this.segments.length - 1][1] === 0) {
      // 行驶中直接结束，闭合最后一段
      this.segments[this.segments.length - 1][1] = Date.now();
      // 记录最后一段里程
      this.segDistances.push(Math.round((this.currentDistance - this.segmentStartDistance) * 1000) / 1000);
    }
    if (this.locationCallback) {
      geoLocationManager.off('locationChange', this.locationCallback);
      this.locationCallback = null;
    }
    if (this.weakSignalTimer !== -1) {
      clearTimeout(this.weakSignalTimer);
      this.weakSignalTimer = -1;
    }
    this.currentSpeed = 0;
    this.driveStatus = 0;
    this.stopBackgroundRunning();
    const endTime: number = Date.now();
    const drivingMs: number = endTime - this.startTime - this.totalPausedTime;

    // 只要有实际行驶时长（哪怕GPS信号弱里程为0）也保存记录，保证断网/弱信号场景可用。
    // 先以默认“其他”落库，避免未选类型就杀应用导致记录丢失；后续选标签只做更新。
    if (this.currentDistance > 0.01 || drivingMs > 30000) {
      const date: Date = new Date();
      const dateStr: string = `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
      const record: DriveRecord = {
        startTime: this.startTime,
        endTime: endTime,
        distance: this.currentDistance,
        date: dateStr,
        drivingDuration: drivingMs,
        segments: JSON.stringify(this.segments),
        segDistances: JSON.stringify(this.segDistances),
        label: '其他'
      };
      const rowId: number = await DbHelper.addRecord(record);
      record.id = rowId;
      this.pendingRecord = record;
    }
    this.clearDriveState();
    this.getUIContext().getPromptAction().showToast({ message: this.pendingRecord ? '行程已结束，请选择类型' : '行程已结束' });
  }

  // 给待分类记录选定标签并更新落库
  private async commitPendingLabel(label: string) {
    if (!this.pendingRecord || this.pendingRecord.id == null) {
      return;
    }
    await DbHelper.updateRecordLabel(this.pendingRecord.id, label);
    this.pendingRecord = null;
    this.loadStatistics();
    this.loadHistory();
    this.getUIContext().getPromptAction().showToast({ message: `已记为${label}` });
  }

  // 修改历史记录的标签
  private async confirmLabel(id: number, label: string) {
    await DbHelper.updateRecordLabel(id, label);
    this.editingLabelId = -1;
    this.recordList = await DbHelper.getAllRecords();
    this.loadStatistics();
    this.syncDetailRecord(id);
    this.getUIContext().getPromptAction().showToast({ message: '已更新类型' });
  }

  private getLabelTarget(): DriveRecord | undefined {
    return this.recordList.find((r: DriveRecord) => r.id === this.editingLabelId);
  }

  private labelTargetName(): string {
    const t: DriveRecord | undefined = this.getLabelTarget();
    return t ? (t.name || t.date) : '';
  }

  private labelTargetLabel(): string {
    const t: DriveRecord | undefined = this.getLabelTarget();
    return t ? (t.label || '其他') : '其他';
  }

  private labelTargetMeta(): string {
    const t: DriveRecord | undefined = this.getLabelTarget();
    if (!t) {
      return '';
    }
    return `${t.distance.toFixed(2)} km · ${this.formatDuration(t)} · ${this.formatTime(t.startTime)} - ${this.formatTime(t.endTime)}`;
  }

  private isLabelActive(label: string): boolean {
    const target: DriveRecord | undefined = this.getLabelTarget();
    const current: string = target ? (target.label || '其他') : '其他';
    return current === label;
  }

  // 保存改名/分类后，同步刷新当前详情卡片展示的记录
  private syncDetailRecord(id: number) {
    if (this.detailRecord && this.detailRecord.id === id) {
      const found: DriveRecord | undefined = this.recordList.find((r: DriveRecord) => r.id === id);
      if (found) {
        this.detailRecord = found;
      }
    }
  }

  private async loadStatistics() {
    const now: Date = new Date();
    const year: number = now.getFullYear();
    const month: number = now.getMonth();
    const day: number = now.getDate();
    const nowTime: number = now.getTime();

    const dayStart: number = new Date(year, month, day).getTime();
    const weekDay: number = now.getDay() === 0 ? 7 : now.getDay();
    const weekStart: number = new Date(year, month, day - weekDay + 1).getTime();
    const monthStart: number = new Date(year, month, 1).getTime();
    const yearStart: number = new Date(year, 0, 1).getTime();

    this.dayTotal = await DbHelper.getTotalDistance(dayStart, nowTime);
    this.weekTotal = await DbHelper.getTotalDistance(weekStart, nowTime);
    this.monthTotal = await DbHelper.getTotalDistance(monthStart, nowTime);
    this.yearTotal = await DbHelper.getTotalDistance(yearStart, nowTime);
  }

  private async loadHistory() {
    this.recordList = await DbHelper.getAllRecords();
    // 汇总统计：总里程、总次数、平均单次里程
    let totalDist: number = 0;
    this.overallCount = this.recordList.length;
    for (const item of this.recordList) {
      totalDist += item.distance;
    }
    this.overallDistance = Math.round(totalDist * 100) / 100;
    this.overallAvg = this.overallCount > 0 ? Math.round((totalDist / this.overallCount) * 100) / 100 : 0;
  }

  // 按标签统计总里程（用于统计页标签汇总卡片）
  private labelTotal(label: string): number {
    let total: number = 0;
    for (const item of this.recordList) {
      if ((item.label || '其他') === label) {
        total += item.distance;
      }
    }
    return Math.round(total * 100) / 100;
  }

  // 当前筛选条件下的记录列表
  private filteredRecords(): DriveRecord[] {
    return this.recordList.filter((item: DriveRecord) =>
      this.filterLabel === '全部' || (item.label || '其他') === this.filterLabel);
  }

  private formatTime(timestamp: number): string {
    const date: Date = new Date(timestamp);
    return `${String(date.getHours()).padStart(2, '0')}:${String(date.getMinutes()).padStart(2, '0')}`;
  }

  // 行程用时格式化：优先用drivingDuration（实际行驶时间），旧记录没有就用总时间
  private formatDuration(item: DriveRecord): string {
    let ms: number;
    if (item.drivingDuration && item.drivingDuration > 0) {
      ms = item.drivingDuration;
    } else {
      ms = item.endTime - item.startTime;
    }
    return this.formatMs(ms);
  }

  // 毫秒转可读时长：不足 1 分钟按秒显示
  private formatMs(ms: number): string {
    if (ms < 60000) {
      const sec: number = Math.round(ms / 1000);
      if (sec >= 60) {
        return '1分钟';
      }
      return `${Math.max(sec, 0)}秒`;
    }
    const minutes: number = Math.round(ms / 60000);
    if (minutes < 60) {
      return `${minutes}分钟`;
    } else {
      const hours: number = Math.floor(minutes / 60);
      const restMinutes: number = minutes % 60;
      return `${hours}小时${restMinutes}分钟`;
    }
  }

  // 解析分段时间JSON，返回 [[开始,结束],...]
  private parseSegments(item: DriveRecord): number[][] {
    if (!item.segments || item.segments.length === 0) {
      return [];
    }
    try {
      return JSON.parse(item.segments) as number[][];
    } catch (err) {
      return [];
    }
  }

  // 解析分段里程JSON，返回 [0.05, 0.08,...]
  private parseSegDistances(item: DriveRecord): number[] {
    if (!item.segDistances || item.segDistances.length === 0) {
      return [];
    }
    try {
      return JSON.parse(item.segDistances) as number[];
    } catch (err) {
      return [];
    }
  }

  // 取有时长的分段：0 里程段保留并标注为无位移（停车/弱信号），只滤掉时长为 0 的空壳
  private validSegments(item: DriveRecord): ValidSegment[] {
    const segs: number[][] = this.parseSegments(item);
    const dists: number[] = this.parseSegDistances(item);
    const out: ValidSegment[] = [];
    segs.forEach((seg: number[], i: number) => {
      const dist: number = dists[i] ?? 0;
      if (seg[1] - seg[0] > 0) {
        out.push({ seg: seg, dist: dist, noDist: dist <= 0 });
      }
    });
    return out;
  }

  private async confirmRename(id: number) {
    const name: string = this.editName.trim();
    if (name.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '名称不能为空' });
      return;
    }
    await DbHelper.updateRecordName(id, name);
    this.editingId = -1;
    this.detailEditing = false;
    this.recordList = [];
    this.recordList = await DbHelper.getAllRecords();
    this.syncDetailRecord(id);
    this.getUIContext().getPromptAction().showToast({ message: '已重命名' });
  }

  // 保存手动修正后的里程
  private async confirmDistance(id: number) {
    const next: number = Number(this.editDistance);
    if (isNaN(next) || next <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请输入大于 0 的里程' });
      return;
    }
    const cur: DriveRecord | undefined = this.recordList.find((r: DriveRecord) => r.id === id);
    const original: number = (cur && cur.manualDistance) ? (cur.distanceOriginal ?? cur.distance) : (cur?.distance ?? next);
    await DbHelper.updateRecordDistance(id, Math.round(next * 1000) / 1000, original, true);
    this.detailDistanceEditing = false;
    this.recordList = [];
    this.recordList = await DbHelper.getAllRecords();
    this.syncDetailRecord(id);
    this.getUIContext().getPromptAction().showToast({ message: '里程已修正' });
  }

  // 恢复原始定位里程
  private async restoreDistance(id: number) {
    const cur: DriveRecord | undefined = this.recordList.find((r: DriveRecord) => r.id === id);
    const original: number = (cur?.distanceOriginal ?? 0) > 0 ? (cur?.distanceOriginal ?? 0) : (cur?.distance ?? 0);
    await DbHelper.updateRecordDistance(id, original, original, false);
    this.detailDistanceEditing = false;
    this.recordList = [];
    this.recordList = await DbHelper.getAllRecords();
    this.syncDetailRecord(id);
    this.getUIContext().getPromptAction().showToast({ message: '已恢复原始里程' });
  }

  // 保存单条油耗：实际油量升数 与 本条系数（0 跟随全局）
  private async confirmFuel(id: number) {
    const actual: number = Number(this.editFuelActual);
    const override: number = Number(this.editOverride);
    const fuelActual: number = (!isNaN(actual) && actual > 0) ? Math.round(actual * 100) / 100 : 0;
    const ov: number = (!isNaN(override) && override > 0) ? Math.round(override * 10) / 10 : 0;
    await DbHelper.updateRecordFuel(id, fuelActual, ov);
    this.detailFuelEditing = false;
    this.recordList = [];
    this.recordList = await DbHelper.getAllRecords();
    this.syncDetailRecord(id);
    this.getUIContext().getPromptAction().showToast({ message: '油耗已保存' });
  }

  // 可套用油耗系数的记录（健身不计）
  private eligibleFuelRecords(): DriveRecord[] {
    return this.recordList.filter((r: DriveRecord) => (r.label || '其他') !== '健身');
  }

  private isFuelSelected(id: number): boolean {
    return this.selectedFuelIds.indexOf(id) >= 0;
  }

  private toggleFuel(id: number) {
    const idx: number = this.selectedFuelIds.indexOf(id);
    if (idx >= 0) {
      this.selectedFuelIds.splice(idx, 1);
    } else {
      this.selectedFuelIds.push(id);
    }
  }

  private toggleFuelAll() {
    const eligible: DriveRecord[] = this.eligibleFuelRecords();
    if (this.selectedFuelIds.length >= eligible.length && eligible.length > 0) {
      this.selectedFuelIds = [];
    } else {
      this.selectedFuelIds = eligible.map((r: DriveRecord) => r.id!);
    }
  }

  // 批量把弹窗内填写的系数套用到选中记录
  private async saveFuelBatch() {
    const ov: number = Number(this.fuelInput);
    if (isNaN(ov) || ov <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请输入大于 0 的百公里系数' });
      return;
    }
    if (this.selectedFuelIds.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请先勾选要套用的行程' });
      return;
    }
    const n: number = this.selectedFuelIds.length;
    try {
      await DbHelper.updateRecordsCoefficient(this.selectedFuelIds, Math.round(ov * 10) / 10);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '保存失败，请重试' });
      return;
    }
    this.selectedFuelIds = [];
    this.recordList = [];
    this.recordList = await DbHelper.getAllRecords();
    this.showSettings = false;
    this.getUIContext().getPromptAction().showToast({ message: `已套用到 ${n} 条` });
  }

  private confirmDelete(id: number) {
    this.getUIContext().getPromptAction().showDialog({
      title: '删除行程',
      message: '确定删除这条行程吗？删除后无法恢复',
      buttons: [
        { text: '取消', color: '#999999' },
        { text: '删除', color: '#FF4D4F' }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index === 1) {
        DbHelper.deleteRecord(id).then(() => {
          this.loadHistory();
          this.loadStatistics();
          this.getUIContext().getPromptAction().showToast({ message: '已删除' });
        });
      }
    });
  }

  // 行程详情：当前查看的记录挂到 detailRecord，由 detailOverlay 渲染
  private showDetail(item: DriveRecord) {
    this.detailRecord = item;
  }

  // 行驶时长（毫秒）：优先 drivingDuration，旧记录回退总跨度
  private detailDurationMs(item: DriveRecord): number {
    return item.drivingDuration && item.drivingDuration > 0 ? item.drivingDuration : item.endTime - item.startTime;
  }

  // 平均速度 km/h
  private detailAvgSpeed(item: DriveRecord): number {
    const hours: number = this.detailDurationMs(item) / 3600000;
    return hours > 0 ? Math.round((item.distance / hours) * 10) / 10 : 0;
  }

  // 暂停时长（毫秒）= 总跨度 − 行驶时长；旧记录无行驶时长记为 0；不足 1 秒的抖动忽略
  private detailPausedMs(item: DriveRecord): number {
    if (!item.drivingDuration || item.drivingDuration <= 0) {
      return 0;
    }
    const paused: number = (item.endTime - item.startTime) - item.drivingDuration;
    return paused >= 1000 ? paused : 0;
  }

  // 本条百公里系数：有单条覆盖用覆盖值，否则跟随全局
  private detailCoefficient(item: DriveRecord): number {
    const ov: number = item.fuelPer100Override ?? 0;
    return ov > 0 ? ov : this.fuelPer100;
  }

  // 按系数估算的油耗（升）
  private estimateFuel(item: DriveRecord): number {
    return Math.round(item.distance * this.detailCoefficient(item) / 100 * 100) / 100;
  }

  // 实际油耗（升），>0 表示已填
  private actualFuel(item: DriveRecord): number {
    return item.fuelActual ?? 0;
  }

  // 展示油耗：优先实际填录，否则估算
  private displayFuel(item: DriveRecord): number {
    return this.actualFuel(item) > 0 ? this.actualFuel(item) : this.estimateFuel(item);
  }

  private fuelIsActual(item: DriveRecord): boolean {
    return this.actualFuel(item) > 0;
  }

  // CSV 字段转义：含逗号、引号、换行时用双引号包裹并转义内部引号
  private csvEscape(value: string): string {
    if (/[",\r\n]/.test(value)) {
      return '"' + value.replace(/"/g, '""') + '"';
    }
    return value;
  }

  // 同步写文本文件到应用沙箱
  private writeTextFileSync(path: string, text: string): void {
    const file = fileIo.openSync(path,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, text, { encoding: 'utf-8' });
    } finally {
      fileIo.closeSync(file);
    }
  }

  // 导出全部行程：生成 CSV 和 JSON，拉起系统分享
  private async exportRecords(): Promise<void> {
    if (this.recordList.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '暂无行程可导出' });
      return;
    }
    try {
    const context = getContext(this) as common.UIAbilityContext;
    const now: Date = new Date();
    const pad = (n: number): string => String(n).padStart(2, '0');
    const stamp: string = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}_${pad(now.getHours())}${pad(now.getMinutes())}`;

    const dir: string = `${context.filesDir}/export`;
    try {
      fileIo.mkdirSync(dir, true);
    } catch (mkdirErr) {
      // 目录已存在时忽略 File exists 错误
    }

    // 组装 CSV（带 BOM，Excel 打开中文不乱码）
    const header: string[] = ['日期', '开始时间', '结束时间', '里程(公里)', '用时', '类型', '备注', '分段时间', '分段里程'];
    const csvLines: string[] = [header.join(',')];
    for (const item of this.recordList) {
      const segs: number[][] = this.parseSegments(item);
      const segTimes: string = segs.map((s: number[]) => `${this.formatTime(s[0])}-${this.formatTime(s[1])}`).join(' | ');
      const segDists: string = this.parseSegDistances(item).map((d: number) => d.toFixed(2)).join(' | ');
      const row: string[] = [
        item.date,
        this.formatTime(item.startTime),
        this.formatTime(item.endTime),
        item.distance.toFixed(2),
        this.formatDuration(item),
        item.label || '其他',
        item.name || '',
        segTimes,
        segDists
      ];
      csvLines.push(row.map((v: string) => this.csvEscape(v)).join(','));
    }
    const csvText: string = '\uFEFF' + csvLines.join('\r\n');

    // 组装 JSON 备份（保留全部分段明细字段）
    const jsonRecords: ExportRecord[] = this.recordList.map((item: DriveRecord): ExportRecord => {
      return {
        startTime: item.startTime,
        endTime: item.endTime,
        distance: item.distance,
        date: item.date,
        name: item.name ?? '',
        drivingDuration: item.drivingDuration ?? 0,
        segments: item.segments ?? '',
        segDistances: item.segDistances ?? '',
        label: item.label ?? '其他',
        distanceOriginal: item.distanceOriginal ?? 0,
        manualDistance: item.manualDistance ?? false,
        fuelActual: item.fuelActual ?? 0,
        fuelPer100Override: item.fuelPer100Override ?? 0
      };
    });
    const jsonPayload: ExportPayload = {
      app: '姜小白里程计',
      version: '1.1.1',
      exportedAt: now.toISOString(),
      count: this.recordList.length,
      records: jsonRecords
    };
    const jsonText: string = JSON.stringify(jsonPayload, null, 2);

    const csvPath: string = `${dir}/mileage_record_${stamp}.csv`;
    const jsonPath: string = `${dir}/mileage_record_${stamp}.json`;
    this.writeTextFileSync(csvPath, csvText);
    this.writeTextFileSync(jsonPath, jsonText);

    const csvUri: string = fileUri.getUriFromPath(csvPath);
    const jsonUri: string = fileUri.getUriFromPath(jsonPath);

    const shareData: systemShare.SharedData = new systemShare.SharedData({
      utd: 'general.comma-separated-values-text',
      uri: csvUri,
      title: `里程记录_${stamp}.csv`
    });
    shareData.addRecord({
      utd: 'general.object',
      uri: jsonUri,
      title: `里程记录_${stamp}.json`
    });

    const controller: systemShare.ShareController = new systemShare.ShareController(shareData);
    try {
      await controller.show(context, {
        selectionMode: systemShare.SelectionMode.BATCH,
        previewMode: systemShare.SharePreviewMode.DEFAULT
      });
    } catch (batchErr) {
      // 批量分享被设备拒绝时，降级为单选模式重试
      await controller.show(context, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DEFAULT
      });
    }
    } catch (err) {
      console.error('导出失败: ' + JSON.stringify(err));
      this.getUIContext().getPromptAction().showToast({ message: '导出失败，请重试' });
    }
  }

  // 时间戳转 yyyy-MM-dd
  private tsToDate(ts: number): string {
    const d: Date = new Date(ts);
    const pad = (n: number): string => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  }

  // 从 JSON 备份导入行程（换机迁移/恢复），按开始+结束+里程去重
  private async importRecords(): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    try {
      const documentPicker = new picker.DocumentViewPicker(context);
      const uris: string[] = await documentPicker.select({
        fileSuffixFilters: ['JSON 备份|.json'],
        maxSelectNumber: 1
      });
      if (uris.length === 0) {
        return;
      }
      const fdFile: fileIo.File = await fileIo.open(uris[0], fileIo.OpenMode.READ_ONLY);
      let content: string = '';
      try {
        const stat: fileIo.Stat = await fileIo.stat(uris[0]);
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        const readLen: number = await fileIo.read(fdFile.fd, buf);
        const view: Uint8Array = new Uint8Array(buf, 0, readLen);
        content = util.TextDecoder.create('utf-8').decodeToString(view);
      } finally {
        await fileIo.close(fdFile);
      }
      const payload: ExportPayload = JSON.parse(content) as ExportPayload;
      if (!payload || !Array.isArray(payload.records)) {
        this.getUIContext().getPromptAction().showToast({ message: '文件格式不正确，请选择备份文件' });
        return;
      }
      const existKeys: Set<string> = new Set();
      for (const r of this.recordList) {
        existKeys.add(`${r.startTime}-${r.endTime}-${r.distance}`);
      }
      let added: number = 0;
      let skipped: number = 0;
      for (const rec of payload.records) {
        const key: string = `${rec.startTime}-${rec.endTime}-${rec.distance}`;
        if (existKeys.has(key)) {
          skipped++;
          continue;
        }
        const record: DriveRecord = {
          startTime: rec.startTime,
          endTime: rec.endTime,
          distance: rec.distance,
          date: rec.date || this.tsToDate(rec.startTime),
          name: rec.name || '',
          drivingDuration: rec.drivingDuration || 0,
          segments: rec.segments || '',
          segDistances: rec.segDistances || '',
          label: rec.label || '其他',
          distanceOriginal: rec.distanceOriginal ?? 0,
          manualDistance: rec.manualDistance ?? false,
          fuelActual: rec.fuelActual ?? 0,
          fuelPer100Override: rec.fuelPer100Override ?? 0
        };
        await DbHelper.addRecord(record);
        existKeys.add(key);
        added++;
      }
      await this.loadHistory();
      await this.loadStatistics();
      const msg: string = skipped > 0 ? `导入 ${added} 条，跳过重复 ${skipped} 条` : `导入 ${added} 条`;
      this.getUIContext().getPromptAction().showToast({ message: msg });
    } catch (err) {
      console.error('导入失败: ' + JSON.stringify(err));
      this.getUIContext().getPromptAction().showToast({ message: '导入失败，请选择有效的备份文件' });
    }
  }

  // ===== 说明书 =====
  private openManual() {
    this.showManual = true;
  }

  private closeManual() {
    this.showManual = false;
  }

  // ===== 油耗设置 =====
  private async loadSettings() {
    try {
      const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'settings_store');
      const v: number = pref.getSync('fuelPer100', 8) as number;
      if (v > 0) {
        this.fuelPer100 = v;
        this.fuelInput = String(v);
      }
    } catch (e) {
      console.error('读取油耗设置失败: ' + JSON.stringify(e));
    }
  }

  private openSettings() {
    this.fuelInput = String(this.fuelPer100);
    this.showSettings = true;
  }

  private async saveSettings() {
    const v: number = Number(this.fuelInput);
    if (!isNaN(v) && v > 0) {
      this.fuelPer100 = Math.round(v * 10) / 10;
      try {
        const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'settings_store');
        pref.putSync('fuelPer100', this.fuelPer100);
        await pref.flush();
      } catch (e) {
        console.error('保存油耗设置失败: ' + JSON.stringify(e));
      }
    }
    this.showSettings = false;
  }

  // ===== 新手教程 =====
  private async checkOnboarding() {
    try {
      const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'guide_store');
      const done: boolean = pref.getSync('onboarded', false) as boolean;
      if (!done) {
        this.startOnboarding();
      }
    } catch (e) {
      this.startOnboarding();
    }
  }

  private startOnboarding() {
    this.onStep = 0;
    this.currentTab = this.onboardingSteps[0].tab;
    this.showOnboarding = true;
  }

  private nextOnboarding() {
    if (this.onStep >= this.onboardingSteps.length - 1) {
      this.finishOnboarding();
      return;
    }
    this.onStep++;
    this.currentTab = this.onboardingSteps[this.onStep].tab;
  }

  private async finishOnboarding() {
    try {
      const pref: preferences.Preferences = await preferences.getPreferences(getContext(this), 'guide_store');
      pref.putSync('onboarded', true);
      await pref.flush();
    } catch (e) {
      console.error('教程标记保存失败: ' + JSON.stringify(e));
    }
    this.showOnboarding = false;
  }

  private skipOnboarding() {
    this.finishOnboarding();
  }

  build() {
    Stack() {
      Column() {
        Stack() {
          if (this.currentTab === 0) {
            this.homePage()
          } else if (this.currentTab === 1) {
            this.statisticsPage()
          } else {
            this.historyPage()
          }
        }
        .layoutWeight(1)

        Row() {
          this.tabItem('首页', 0)
          this.tabItem('统计', 1)
          this.tabItem('历史', 2)
        }
        .width('100%')
        .height(56)
        .backgroundColor('#FFFFFF')
        .border({ width: { top: 1 }, color: '#EEEEEE' })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#F5F7FA')

      if (this.showManual) {
        this.manualOverlay()
      }
      if (this.showOnboarding) {
        this.onboardingOverlay()
      }
      if (this.detailRecord) {
        this.detailOverlay()
      }
      if (this.showSettings) {
        this.settingsOverlay()
      }
      if (this.editingLabelId >= 0) {
        this.labelPickerOverlay()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F5F7FA')
  }

  @Builder
  manualSection(title: string, body: string) {
    Column() {
      Text(title)
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor('#007DFF')
        .margin({ bottom: 6 })
      Text(body)
        .fontSize(14)
        .fontColor('#333333')
        .lineHeight(22)
    }
    .width('100%')
    .padding(14)
    .backgroundColor('#F7F8FA')
    .borderRadius(12)
    .margin({ bottom: 12 })
  }

  @Builder
  manualOverlay() {
    Stack() {
      Column() {
        Row() {
          Text('使用说明')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor('#1A1A1A')
          Blank()
          Text('关闭')
            .fontSize(15)
            .fontColor('#007DFF')
            .onClick(() => {
              this.closeManual();
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 20, bottom: 12 })

        Scroll() {
          Column() {
            this.manualSection('① 开始记录', '点首页中间的大圆按钮「开始行程」，App 通过手机定位累计行驶里程，页面上方实时显示当前里程和速度。')
            this.manualSection('② 暂停 / 继续', '行驶中按钮变为「暂停」，临时停下时点一下；需要继续时点「继续」，里程接着累计。')
            this.manualSection('③ 结束并分类', '点「结束行程」后，选一个类型（通勤 / 健身 / 自驾 / 其他），本次行程才会保存到历史。其中「健身」对应步行、骑行，不估算油耗。')
            this.manualSection('④ 里程统计', '统计页汇总总里程、总次数、平均每次里程，并按今日、本周、本月、本年和各分类分别累计。')
            this.manualSection('⑤ 历史管理', '历史页可查看每条行程详情、重命名、修改分类或删除；顶部标签可按类型筛选。')
            this.manualSection('⑥ 备份与迁移', '导出会生成 CSV 表格（方便电脑查看）和 JSON 备份文件；换机或重装时，导入 JSON 即可恢复，重复记录自动跳过。CSV 仅用于查看，不能用来导入。')
            this.manualSection('⑦ 隐私说明', '本应用为单机应用，无需联网，定位和行程数据都保存在本机，不上传服务器。')
          }
          .width('100%')
          .padding({ left: 20, right: 20, bottom: 90 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)

        Column({ space: 12 }) {
          Button('油耗设置')
            .width('90%')
            .height(44)
            .fontSize(15)
            .fontColor('#007DFF')
            .backgroundColor('#E8F1FF')
            .borderRadius(22)
            .onClick(() => {
              this.openSettings();
            })
          Button('重新查看新手教程')
            .width('90%')
            .height(44)
            .fontSize(15)
            .fontColor('#FFFFFF')
            .backgroundColor('#007DFF')
            .borderRadius(22)
            .onClick(() => {
              this.closeManual();
              this.startOnboarding();
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
        .margin({ bottom: 20 })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#FFFFFF')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('rgba(0,0,0,0.45)')
  }

  @Builder
  onboardingOverlay() {
    Column() {
      Blank().layoutWeight(1)
      Column() {
        Row() {
          Text(this.onboardingSteps[this.onStep].title)
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor('#1A1A1A')
          Blank()
          Text('跳过教程')
            .fontSize(14)
            .fontColor('#999999')
            .onClick(() => {
              this.skipOnboarding();
            })
        }
        .width('100%')
        .margin({ bottom: 10 })

        Text(this.onboardingSteps[this.onStep].desc)
          .fontSize(14)
          .fontColor('#333333')
          .lineHeight(22)
          .margin({ bottom: 16 })

        Row() {
          Text(`${this.onStep + 1} / ${this.onboardingSteps.length}`)
            .fontSize(13)
            .fontColor('#999999')
          Blank()
          Button(this.onStep === this.onboardingSteps.length - 1 ? '完成' : '下一步')
            .width(110)
            .height(40)
            .fontSize(15)
            .fontColor('#FFFFFF')
            .backgroundColor('#007DFF')
            .borderRadius(20)
            .onClick(() => {
              this.nextOnboarding();
            })
        }
        .width('100%')
      }
      .width('90%')
      .padding(20)
      .backgroundColor('#FFFFFF')
      .borderRadius(16)
      .margin({ bottom: 30 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('rgba(0,0,0,0.45)')
    .onClick(() => {
      this.nextOnboarding();
    })
  }

  @Builder
  settingsOverlay() {
    Stack() {
      Column() {
        Text('油耗设置')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#1A1A1A')
          .margin({ bottom: 12 })
        Text('全局百公里系数用于估算未单独设置的行程；勾选记录后可把同一系数套用到这些行程。健身（步行/骑行）不计油耗。')
          .fontSize(13)
          .fontColor('#666666')
          .lineHeight(20)
          .margin({ bottom: 16 })

        // 全局系数输入
        Row({ space: 8 }) {
          TextInput({ text: this.fuelInput })
            .type(InputType.NUMBER_DECIMAL)
            .layoutWeight(1)
            .height(44)
            .fontSize(15)
            .borderRadius(10)
            .backgroundColor('#F5F7FA')
            .onChange((v: string) => { this.fuelInput = v; })
          Text('L/100km')
            .fontSize(14)
            .fontColor('#666666')
        }
        .width('100%')

        Row({ space: 12 }) {
          Button('保存全局')
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .fontColor('#666666')
            .backgroundColor('#F5F7FA')
            .borderRadius(20)
            .onClick(() => { this.saveSettings(); })
          Button('批量套用')
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .fontColor('#FFFFFF')
            .backgroundColor('#007DFF')
            .borderRadius(20)
            .onClick(() => { this.saveFuelBatch(); })
        }
        .width('100%')
        .margin({ top: 12 })

        // 按记录多选
        Row() {
          Text('按记录套用')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor('#333333')
            .layoutWeight(1)
          Button(this.selectedFuelIds.length >= this.eligibleFuelRecords().length && this.eligibleFuelRecords().length > 0 ? '取消全选' : '全选')
            .height(28)
            .fontSize(12)
            .fontColor('#007DFF')
            .backgroundColor('#E8F1FF')
            .borderRadius(14)
            .onClick(() => { this.toggleFuelAll(); })
        }
        .width('100%')
        .margin({ top: 16, bottom: 8 })

        List({ space: 8 }) {
          ForEach(this.eligibleFuelRecords(), (r: DriveRecord) => {
            ListItem() {
              Row() {
                Text(this.isFuelSelected(r.id!) ? '●' : '○')
                  .fontSize(18)
                  .fontColor(this.isFuelSelected(r.id!) ? '#007DFF' : '#CCCCCC')
                  .margin({ right: 10 })
                Column() {
                  Text(r.name || r.date)
                    .fontSize(13)
                    .fontColor('#333333')
                  Text(`${r.distance.toFixed(2)} km · ${(r.fuelPer100Override ?? 0) > 0 ? `${r.fuelPer100Override} L/100km` : '跟随全局'}`)
                    .fontSize(11)
                    .fontColor('#999999')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
              .padding(10)
              .backgroundColor('#F5F7FA')
              .borderRadius(10)
              .onClick(() => { this.toggleFuel(r.id!); })
            }
          }, (r: DriveRecord) => `${r.id}`)
        }
        .constraintSize({ maxHeight: 240 })
        .width('100%')

        Button('取消')
          .width('100%')
          .height(44)
          .fontSize(15)
          .fontColor('#666666')
          .backgroundColor('#F5F7FA')
          .borderRadius(22)
          .margin({ top: 16 })
          .onClick(() => {
            this.selectedFuelIds = [];
            this.showSettings = false;
          })
      }
      .width('86%')
      .padding(24)
      .backgroundColor('#FFFFFF')
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('rgba(0,0,0,0.45)')
  }

  @Builder
  detailOverlay() {
    Stack() {
      Column() {
        Text('行程详情')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#1A1A1A')
          .margin({ bottom: 16 })
        if (this.detailRecord && this.detailEditing) {
          Row({ space: 8 }) {
            TextInput({ text: this.editName, placeholder: '输入行程名称' })
              .layoutWeight(1)
              .height(40)
              .fontColor('#333333')
              .placeholderColor('#999999')
              .backgroundColor('#F5F7FA')
              .borderRadius(8)
              .onChange((value: string) => {
                this.editName = value;
              })
            Button('保存')
              .height(40)
              .fontSize(14)
              .fontColor('#FFFFFF')
              .backgroundColor('#007DFF')
              .onClick(() => {
                this.confirmRename(this.detailRecord!.id!);
              })
            Button('取消')
              .height(40)
              .fontSize(14)
              .fontColor('#999999')
              .backgroundColor('#F0F0F0')
              .onClick(() => {
                this.detailEditing = false;
              })
          }
          .width('100%')
          .margin({ bottom: 12 })
        }
        if (this.detailRecord) {
          // 主信息：里程大字 + 日期/用时/均速
          Column() {
            Row() {
              Text(this.detailRecord.distance.toFixed(2))
                .fontSize(28)
                .fontWeight(FontWeight.Bold)
                .fontColor('#007DFF')
              Text('公里')
                .fontSize(14)
                .fontColor('#999999')
                .margin({ left: 6 })
            }
            if (this.detailRecord.manualDistance) {
              Text(`原值 ${(this.detailRecord.distanceOriginal ?? 0).toFixed(2)} km · 已手动修正`)
                .fontSize(11)
                .fontColor('#BBBBBB')
                .margin({ top: 4 })
            }
            Text(`${this.detailRecord.date} · ${this.formatMs(this.detailDurationMs(this.detailRecord))} · 均速 ${this.detailAvgSpeed(this.detailRecord).toFixed(1)} km/h`)
              .fontSize(12)
              .fontColor('#999999')
              .margin({ top: 8 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#F5F7FA')
          .borderRadius(12)
          .alignItems(HorizontalAlign.Center)

          // 里程修正编辑态
          if (this.detailDistanceEditing) {
            Row({ space: 8 }) {
              TextInput({ text: this.editDistance, placeholder: '修正里程（公里）' })
                .type(InputType.NUMBER_DECIMAL)
                .layoutWeight(1)
                .height(40)
                .backgroundColor('#F5F7FA')
                .borderRadius(8)
                .onChange((v: string) => { this.editDistance = v; })
              Button('保存')
                .height(40)
                .fontSize(13)
                .fontColor('#FFFFFF')
                .backgroundColor('#007DFF')
                .onClick(() => { this.confirmDistance(this.detailRecord!.id!); })
              Button('取消')
                .height(40)
                .fontSize(13)
                .fontColor('#999999')
                .backgroundColor('#F0F0F0')
                .onClick(() => { this.detailDistanceEditing = false; })
            }
            .width('100%')
            .margin({ top: 10 })
            if (this.detailRecord.manualDistance) {
              Text('恢复原始定位里程')
                .fontSize(12)
                .fontColor('#007DFF')
                .margin({ top: 6 })
                .onClick(() => { this.restoreDistance(this.detailRecord!.id!); })
            }
          }

          // 分段明细（含无位移段；单段也列出起止）
          if (this.validSegments(this.detailRecord).length > 0) {
            Text('分段明细')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#333333')
              .margin({ top: 16, bottom: 4 })
            ForEach(this.validSegments(this.detailRecord), (s: ValidSegment, idx: number) => {
              Row() {
                Text(`第${idx + 1}段  ${this.formatTime(s.seg[0])} - ${this.formatTime(s.seg[1])}`)
                  .fontSize(12)
                  .fontColor('#555555')
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (s.noDist) {
                  Text('停车/无位移')
                    .fontSize(12)
                    .fontColor('#BBBBBB')
                    .margin({ left: 8 })
                } else {
                  Text(`${this.formatMs(s.seg[1] - s.seg[0])} · ${s.dist.toFixed(2)} km`)
                    .fontSize(12)
                    .fontColor('#999999')
                    .margin({ left: 8 })
                }
              }
              .width('100%')
              .padding({ top: 6, bottom: 6 })
              .border({ width: { bottom: 1 }, color: '#F0F0F0' })
            }, (s: ValidSegment, idx: number) => `${s.seg[0]}-${s.seg[1]}`)
          }

          // 暂停时长（有暂停才显示）
          if (this.detailPausedMs(this.detailRecord) > 0) {
            Text(`暂停：${this.formatMs(this.detailPausedMs(this.detailRecord))}`)
              .fontSize(12)
              .fontColor('#999999')
              .margin({ top: 10 })
          }

          // 油耗（健身不计）：实际填录优先，否则按系数估算；可在本条修改
          if ((this.detailRecord.label || '其他') !== '健身') {
            if (!this.detailFuelEditing) {
              Row() {
                Text(`油耗：约 ${this.displayFuel(this.detailRecord).toFixed(2)} 升`)
                  .fontSize(13)
                  .fontColor('#333333')
                Text(this.fuelIsActual(this.detailRecord) ? '实际' : `估算 · 按 ${this.detailCoefficient(this.detailRecord)} L/100km`)
                  .fontSize(11)
                  .fontColor('#999999')
                  .margin({ left: 8 })
              }
              .width('100%')
              .margin({ top: 10 })
              Text('修改油耗')
                .fontSize(13)
                .fontColor('#007DFF')
                .margin({ top: 4 })
                .onClick(() => {
                  this.detailFuelEditing = true;
                  this.editFuelActual = this.actualFuel(this.detailRecord!) > 0 ? String(this.actualFuel(this.detailRecord!)) : '';
                  this.editOverride = (this.detailRecord!.fuelPer100Override ?? 0) > 0 ? String(this.detailRecord!.fuelPer100Override) : '';
                })
            } else {
              Column() {
                Row({ space: 8 }) {
                  TextInput({ text: this.editFuelActual, placeholder: '油量（升）' })
                    .type(InputType.NUMBER_DECIMAL)
                    .layoutWeight(1)
                    .height(40)
                    .fontSize(13)
                    .backgroundColor('#F5F7FA')
                    .borderRadius(8)
                    .onChange((v: string) => { this.editFuelActual = v; })
                  TextInput({ text: this.editOverride, placeholder: '百公里系数' })
                    .type(InputType.NUMBER_DECIMAL)
                    .layoutWeight(1)
                    .height(40)
                    .fontSize(13)
                    .backgroundColor('#F5F7FA')
                    .borderRadius(8)
                    .onChange((v: string) => { this.editOverride = v; })
                }
                Row({ space: 8 }) {
                  Button('保存')
                    .height(40)
                    .fontSize(13)
                    .fontColor('#FFFFFF')
                    .backgroundColor('#007DFF')
                    .onClick(() => { this.confirmFuel(this.detailRecord!.id!); })
                  Button('取消')
                    .height(40)
                    .fontSize(13)
                    .fontColor('#999999')
                    .backgroundColor('#F0F0F0')
                    .onClick(() => { this.detailFuelEditing = false; })
                }
                .margin({ top: 8 })
              }
              .width('100%')
              .margin({ top: 10 })
              Text('百公里系数单位 L/100km；留空或填 0 则跟随全局')
                .fontSize(11)
                .fontColor('#BBBBBB')
                .margin({ top: 4 })
            }
          }

          // 操作入口：改名、分类、修正里程
          Row({ space: 18 }) {
            Text('改名')
              .fontSize(13)
              .fontColor('#007DFF')
              .onClick(() => {
                this.detailEditing = true;
                this.editName = this.detailRecord!.name || '';
              })
            Text('分类')
              .fontSize(13)
              .fontColor('#007DFF')
              .onClick(() => {
                this.editingLabelId = this.detailRecord!.id!;
              })
            Text('修正里程')
              .fontSize(13)
              .fontColor('#007DFF')
              .onClick(() => {
                this.detailDistanceEditing = true;
                this.editDistance = String(this.detailRecord!.distance);
              })
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .margin({ top: 18 })
        }

        Button('知道了')
          .width('100%')
          .height(44)
          .fontSize(15)
          .fontColor('#666666')
          .backgroundColor('#F5F7FA')
          .borderRadius(22)
          .margin({ top: 20 })
          .onClick(() => {
            this.detailRecord = null;
            this.detailEditing = false;
            this.detailDistanceEditing = false;
            this.detailFuelEditing = false;
          })
      }
      .width('86%')
      .padding(24)
      .backgroundColor('#FFFFFF')
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('rgba(0,0,0,0.45)')
  }

  @Builder
  labelPickerOverlay() {
    Stack() {
      Column() {
        Text('修改分类')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#1A1A1A')
          .margin({ bottom: 16 })
        if (this.getLabelTarget()) {
          Column() {
            Row() {
              Text(this.labelTargetName())
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor('#333333')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.labelTargetLabel())
                .fontSize(10)
                .fontColor('#007DFF')
                .backgroundColor('#E8F1FF')
                .borderRadius(8)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .margin({ left: 8 })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            Text(this.labelTargetMeta())
              .fontSize(12)
              .fontColor('#999999')
              .margin({ top: 6 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#F5F7FA')
          .borderRadius(10)
          .alignItems(HorizontalAlign.Start)
          .margin({ bottom: 16 })
        }
        Row({ space: 10 }) {
          ForEach(this.labelList, (label: string) => {
            Text(label)
              .fontSize(14)
              .fontColor(this.isLabelActive(label) ? '#FFFFFF' : '#666666')
              .backgroundColor(this.isLabelActive(label) ? '#007DFF' : '#F0F0F0')
              .borderRadius(14)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .onClick(() => {
                this.confirmLabel(this.editingLabelId, label);
              })
          }, (label: string) => label)
        }
        .margin({ bottom: 20 })
        Button('取消')
          .width('100%')
          .height(44)
          .fontSize(15)
          .fontColor('#666666')
          .backgroundColor('#F5F7FA')
          .borderRadius(22)
          .onClick(() => {
            this.editingLabelId = -1;
          })
      }
      .width('86%')
      .padding(24)
      .backgroundColor('#FFFFFF')
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('rgba(0,0,0,0.45)')
  }

  @Builder
  tabItem(title: string, index: number) {
    Column() {
      Text(title)
        .fontSize(16)
        .fontColor(this.currentTab === index ? '#007DFF' : '#999999')
        .fontWeight(this.currentTab === index ? FontWeight.Medium : FontWeight.Normal)
    }
    .layoutWeight(1)
    .height(56)
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.currentTab = index;
      if (index === 1) {
        this.loadStatistics();
        this.loadHistory();
      } else if (index === 2) {
        this.loadHistory();
      }
    })
  }

  // 首页：开始/暂停/继续大圆按钮 + 结束行程小按钮
  @Builder
  homePage() {
    Column() {
      Row() {
        Row()
          .width(30)
        Text('姜小白里程计')
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .fontSize(28)
          .fontWeight(FontWeight.Bold)
          .fontColor('#007DFF')
        Text('?')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor('#007DFF')
          .width(30)
          .height(30)
          .textAlign(TextAlign.Center)
          .backgroundColor('#F0F0F0')
          .borderRadius(15)
          .onClick(() => {
            this.openManual();
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20 })
      .margin({ top: 60, bottom: 40 })

      Text(this.currentDistance.toFixed(2))
        .fontSize(80)
        .fontWeight(FontWeight.Bold)
        .fontColor('#007DFF')

      Text('公里')
        .fontSize(18)
        .fontColor('#999999')
        .margin({ bottom: 8 })

      Text(this.debugLocation)
        .fontSize(13)
        .fontColor('#999999')
        .margin({ bottom: 4 })

      Text(this.debugCoord)
        .fontSize(11)
        .fontColor('#BBBBBB')
        .margin({ bottom: 8 })

      // 实时速度：行程中显示，空闲时占位保持布局稳定
      if (this.driveStatus !== 0) {
        Row() {
          Text('实时速度')
            .fontSize(13)
            .fontColor('#999999')
          Text(this.currentSpeed.toFixed(1))
            .fontSize(32)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.currentSpeed > 0 ? '#FA8C16' : '#999999')
            .margin({ left: 8 })
          Text('km/h')
            .fontSize(13)
            .fontColor('#999999')
            .margin({ left: 4 })
        }
        .margin({ bottom: 24 })
      } else {
        Blank().height(56)
      }

      // 结束行程后：当场选择本次类型，选完才落库
      if (this.pendingRecord) {
        Column() {
          Text('本次行程类型')
            .fontSize(15)
            .fontColor('#333333')
            .margin({ bottom: 16 })
          Row() {
            ForEach(this.labelList, (label: string) => {
              Text(label)
                .fontSize(13)
                .fontColor('#FFFFFF')
                .backgroundColor('#007DFF')
                .borderRadius(14)
                .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                .margin({ left: 5, right: 5 })
                .onClick(() => {
                  this.commitPendingLabel(label);
                })
            }, (label: string) => label)
          }
        }
        .width('100%')
        .padding(20)
        .backgroundColor('#FFFFFF')
        .borderRadius(12)
        .margin({ bottom: 24 })
      } else {
        // 大圆按钮：根据三态变色变字
        Button(this.driveStatus === 0 ? '开始行程' : (this.driveStatus === 1 ? '暂停' : '继续'))
          .width(180)
          .height(180)
          .borderRadius(90)
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .backgroundColor(
            this.driveStatus === 0 ? '#52C41A' :  // 空闲=绿色
            this.driveStatus === 1 ? '#FA8C16' :  // 行驶中=橙色
            '#52C41A'                              // 暂停=绿色
          )
          .onClick(() => {
            if (this.driveStatus === 0) {
              this.startDrive();
            } else if (this.driveStatus === 1) {
              this.pauseDrive();
            } else {
              this.resumeDrive();
            }
          })

        // 行程中（行驶或暂停）显示结束按钮
        if (this.driveStatus !== 0) {
          Button('结束行程')
            .width(120)
            .height(40)
            .fontSize(15)
            .fontColor('#FFFFFF')
            .backgroundColor('#FF4D4F')
            .borderRadius(20)
            .margin({ top: 24 })
            .onClick(() => {
              this.endDrive();
            })
        }
      }

      Blank()

      // 单机应用声明：本应用不依赖网络，定位与数据存储均在本机完成
      Text('单机应用 · 无需联网，定位与里程数据均在本机完成')
        .fontSize(11)
        .fontColor('#999999')
        .margin({ bottom: 6 })

      // 备案号（工信部要求挂在显著位置）
      Text('鲁ICP备2026065895号-1A')
        .fontSize(11)
        .fontColor('#BBBBBB')
        .margin({ bottom: 16 })
        .onClick(() => {
          // 点击跳转工信部备案官网
          const context = getContext(this) as common.UIAbilityContext;
          context.openLink('https://beian.miit.gov.cn');
        })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  statisticsPage() {
    Scroll() {
      Column() {
        Text('里程统计')
          .fontSize(28)
          .fontWeight(FontWeight.Bold)
          .fontColor('#007DFF')
          .margin({ top: 60, bottom: 24 })

        // 总览汇总卡片
        Row() {
          this.overviewCard('总里程', this.overallDistance, 2)
          this.overviewCard('总次数', this.overallCount, 0)
          this.overviewCard('平均每次', this.overallAvg, 2)
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 8 })

        Grid() {
          GridItem() {
            this.statCard('今日', this.dayTotal)
          }
          GridItem() {
            this.statCard('本周', this.weekTotal)
          }
          GridItem() {
            this.statCard('本月', this.monthTotal)
          }
          GridItem() {
            this.statCard('本年', this.yearTotal)
          }
        }
        .columnsTemplate('1fr 1fr')
        .rowsTemplate('1fr 1fr')
        .height(240)
        .padding({ left: 20, right: 20, top: 8, bottom: 8 })
        .columnsGap(16)
        .rowsGap(16)
        .width('100%')

        // 按标签汇总：通勤/健身/自驾/其他 各累计里程
        Row() {
          ForEach(this.labelList, (label: string) => {
            Column() {
              Text(label)
                .fontSize(12)
                .fontColor('#666666')
              Text(this.labelTotal(label).toFixed(1))
                .fontSize(18)
                .fontWeight(FontWeight.Bold)
                .fontColor('#007DFF')
                .margin({ top: 4 })
              Text('公里')
                .fontSize(10)
                .fontColor('#999999')
                .margin({ top: 2 })
            }
            .layoutWeight(1)
            .height(84)
            .backgroundColor('#FFFFFF')
            .borderRadius(12)
            .justifyContent(FlexAlign.Center)
            .margin({ left: 4, right: 4 })
          }, (label: string) => label)
        }
        .width('100%')
        .padding({ left: 16, right: 16 })
        .margin({ top: 20 })
        .margin({ bottom: 24 })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  @Builder
  overviewCard(title: string, value: number, decimals: number) {
    Column() {
      Text(title).fontSize(13).fontColor('#666666')
      Text(value.toFixed(decimals)).fontSize(22).fontWeight(FontWeight.Bold).fontColor('#007DFF').margin({ top: 6 })
      Text(title === '总次数' ? '次' : (title === '平均每次' ? '公里/次' : '公里'))
        .fontSize(11)
        .fontColor('#999999')
        .margin({ top: 2 })
    }
    .layoutWeight(1)
    .height(104)
    .backgroundColor('#FFFFFF')
    .borderRadius(12)
    .justifyContent(FlexAlign.Center)
    .margin({ left: 6, right: 6 })
  }

  @Builder
  statCard(title: string, value: number) {
    Column() {
      Text(title).fontSize(16).fontColor('#666666')
      Text(value.toFixed(2)).fontSize(32).fontWeight(FontWeight.Bold).fontColor('#007DFF').margin({ top: 10 })
      Text('公里').fontSize(13).fontColor('#999999').margin({ top: 4 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FFFFFF')
    .borderRadius(16)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  historyPage() {
    Column() {
      Row() {
        Text('历史行程')
          .fontSize(28)
          .fontWeight(FontWeight.Bold)
          .fontColor('#007DFF')
        Row() {
          Text('导入')
            .fontSize(14)
            .fontColor('#007DFF')
            .backgroundColor('#F0F0F0')
            .borderRadius(12)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .onClick(() => {
              this.importRecords();
            })
          Text('导出')
            .fontSize(14)
            .fontColor('#007DFF')
            .backgroundColor('#E8F1FF')
            .borderRadius(12)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .margin({ left: 8 })
            .onClick(() => {
              this.exportRecords();
            })
          Text('?')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor('#007DFF')
            .width(28)
            .height(28)
            .textAlign(TextAlign.Center)
            .backgroundColor('#F0F0F0')
            .borderRadius(14)
            .margin({ left: 8 })
            .onClick(() => {
              this.openManual();
            })
        }
      }
      .width('100%')
      .padding({ left: 20, right: 20 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      .margin({ top: 60, bottom: 20 })

      // 标签筛选：全部/通勤/健身/自驾/其他
      Row() {
        ForEach(['全部'].concat(this.labelList), (label: string) => {
          Text(label)
            .fontSize(12)
            .fontColor(this.filterLabel === label ? '#FFFFFF' : '#666666')
            .backgroundColor(this.filterLabel === label ? '#007DFF' : '#F0F0F0')
            .borderRadius(12)
            .padding({ left: 12, right: 12, top: 4, bottom: 4 })
            .margin({ left: 4, right: 4 })
            .onClick(() => {
              this.filterLabel = label;
            })
        }, (label: string) => label)
      }
      .margin({ bottom: 12 })

      if (this.filteredRecords().length === 0) {
        Text(this.recordList.length === 0 ? '暂无行程记录' : `该类型暂无行程`)
          .fontSize(16)
          .fontColor('#999999')
          .margin({ top: 100 })
      } else {
        List() {
          ForEach(this.filteredRecords(), (item: DriveRecord) => {
            ListItem() {
              if (item.id === this.editingId) {
                Row() {
                  TextInput({ text: this.editName, placeholder: '输入行程名称' })
                    .layoutWeight(1)
                    .height(40)
                    .fontColor('#333333')
                    .placeholderColor('#999999')
                    .backgroundColor('#F0F0F0')
                    .borderRadius(8)
                    .onChange((value: string) => {
                      this.editName = value;
                    })
                  Button('保存')
                    .height(40)
                    .fontSize(14)
                    .backgroundColor('#007DFF')
                    .onClick(() => {
                      this.confirmRename(item.id!);
                    })
                  Button('取消')
                    .height(40)
                    .fontSize(14)
                    .fontColor('#999999')
                    .backgroundColor('#F0F0F0')
                    .onClick(() => {
                      this.editingId = -1;
                    })
                }
                .width('100%')
                .padding(12)
                .backgroundColor('#FFFFFF')
                .borderRadius(12)
                .margin({ bottom: 12 })
              } else {
                Row() {
                  Column() {
                    Row() {
                      Text(item.name || item.date)
                        .fontSize(16)
                        .fontWeight(FontWeight.Medium)
                        .fontColor('#333333')
                      // 行程标签徽标
                      Text(item.label || '其他')
                        .fontSize(10)
                        .fontColor('#007DFF')
                        .backgroundColor('#E8F1FF')
                        .borderRadius(8)
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .margin({ left: 8 })
                    }

                    // 分段时间显示：有分段则逐行（含无位移段），否则单行跨度
                    if (this.validSegments(item).length > 0) {
                      ForEach(this.validSegments(item), (s: ValidSegment, idx: number) => {
                        Row() {
                          Text(`${this.formatTime(s.seg[0])} - ${this.formatTime(s.seg[1])}`)
                            .fontSize(12)
                            .fontColor('#BBBBBB')
                            .layoutWeight(1)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          if (s.noDist) {
                            Text('停车/无位移')
                              .fontSize(12)
                              .fontColor('#BBBBBB')
                              .margin({ left: 8 })
                          } else {
                            Text(`${s.dist.toFixed(2)} km`)
                              .fontSize(12)
                              .fontColor('#999999')
                              .margin({ left: 8 })
                          }
                        }
                        .margin({ top: 2 })
                      }, (s: ValidSegment, idx: number) => `${s.seg[0]}-${s.seg[1]}`)
                      Text(`总行驶：${this.formatDuration(item)} · ${item.distance.toFixed(2)} km`)
                        .fontSize(12)
                        .fontColor('#007DFF')
                        .fontWeight(FontWeight.Medium)
                        .margin({ top: 4 })
                    } else {
                      // 旧记录无分段：显示一行跨度
                      Text(`${this.formatTime(item.startTime)} - ${this.formatTime(item.endTime)}`)
                        .fontSize(12)
                        .fontColor('#BBBBBB')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .margin({ top: 4 })
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  .constraintSize({ maxWidth: '72%' })

                  Column() {
                    Text(`${item.distance.toFixed(2)} km`)
                      .fontSize(18)
                      .fontWeight(FontWeight.Bold)
                      .fontColor('#007DFF')
                    Row() {
                      Text('详情')
                        .fontSize(12)
                        .fontColor('#007DFF')
                        .onClick(() => {
                          this.showDetail(item);
                        })
                      Text('  |  ')
                        .fontSize(12)
                        .fontColor('#DDDDDD')
                      Text('重命名')
                        .fontSize(12)
                        .fontColor('#007DFF')
                        .onClick(() => {
                          this.editingId = item.id!;
                          this.editingLabelId = -1;
                          this.editName = item.name || '';
                        })
                      Text('  |  ')
                        .fontSize(12)
                        .fontColor('#DDDDDD')
                      Text('分类')
                        .fontSize(12)
                        .fontColor('#007DFF')
                        .onClick(() => {
                          this.editingLabelId = item.id!;
                          this.editingId = -1;
                        })
                      Text('  |  ')
                        .fontSize(12)
                        .fontColor('#DDDDDD')
                      Text('删除')
                        .fontSize(12)
                        .fontColor('#FF4D4F')
                        .onClick(() => {
                          this.confirmDelete(item.id!);
                        })
                    }
                    .margin({ top: 6 })
                  }
                  .alignItems(HorizontalAlign.End)
                  .flexShrink(0)
                  .margin({ left: 8 })
                }
                .width('100%')
                .padding(16)
                .backgroundColor('#FFFFFF')
                .borderRadius(12)
                .margin({ bottom: 12 })
              }
            }
          }, (item: DriveRecord) => `${item.id}-${item.name || ''}-${item.label || ''}-${item.distance}`)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 20, right: 20 })
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
  }
}






import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';

// 行程记录数据结构
export interface DriveRecord {
  id?: number;
  startTime: number; // 开始时间戳
  endTime: number;   // 结束时间戳
  distance: number;  // 总里程，单位公里
  date: string;      // 日期 yyyy-MM-dd
  name?: string;     // 行程名称（可自定义）
  drivingDuration?: number; // 实际行驶时长（扣除暂停），毫秒
  segments?: string; // 分段时间JSON，格式 [[段开始,段结束],...]，毫秒时间戳
  segDistances?: string; // 分段里程JSON，格式 [0.05, 0.08,...]，公里
  label?: string; // 行程标签：通勤/健身/自驾/其他
  distanceOriginal?: number; // 手动覆盖前的原始定位里程，公里；未覆盖为 0
  manualDistance?: boolean; // 里程是否被手动覆盖
  fuelActual?: number; // 本次实际消耗油量（升），>0 表示已填，替代估算
  fuelPer100Override?: number; // 本条百公里系数（L/100km），0 表示跟随全局
}

export class DbHelper {
  private static rdbStore: relationalStore.RdbStore | null = null;
  private static readonly TABLE_NAME: string = 'drive_record';

  // 初始化数据库
  static init(context: common.Context): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const config: relationalStore.StoreConfig = {
        name: 'drive_mileage.db',
        securityLevel: relationalStore.SecurityLevel.S1
      };
      relationalStore.getRdbStore(context, config, (err: BusinessError, store: relationalStore.RdbStore) => {
        if (err) {
          reject(err);
          return;
        }
        DbHelper.rdbStore = store;
        // 创建行程表（新装用户直接带 name、drivingDuration、segments、label 列）
        const createSql: string = `CREATE TABLE IF NOT EXISTS ${DbHelper.TABLE_NAME} (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          startTime INTEGER,
          endTime INTEGER,
          distance REAL,
          date TEXT,
          name TEXT,
          drivingDuration INTEGER,
          segments TEXT,
          segDistances TEXT,
          label TEXT
        )`;
        store.executeSql(createSql, (execErr: BusinessError) => {
          if (execErr) {
            reject(execErr);
            return;
          }
          // 老版本升级：给已存在的表补 name 列（重复执行报错，忽略即可）
          const alterSql: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN name TEXT`;
          store.executeSql(alterSql, () => {
            // 列已存在或加列成功，都算通过
          });
          // 老版本升级：补 drivingDuration 列
          const alterDrivingSql: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN drivingDuration INTEGER`;
          store.executeSql(alterDrivingSql, () => {
            // 列已存在或加列成功，都算通过
          });
          // 老版本升级：补 segments 列
          const alterSegmentsSql: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN segments TEXT`;
          store.executeSql(alterSegmentsSql, () => {
            // 列已存在或加列成功，都算通过
          });
          // 老版本升级：补 segDistances 列
          const alterSegDistSql: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN segDistances TEXT`;
          store.executeSql(alterSegDistSql, () => {
            // 列已存在或加列成功，都算通过
          });
          // 老版本升级：补 label 列
          const alterLabelSql: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN label TEXT`;
          store.executeSql(alterLabelSql, () => {
            // 列已存在或加列成功，都算通过
          });
          // 老版本升级：补手动里程与单条油耗列
          const alterDistOrig: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN distanceOriginal REAL`;
          store.executeSql(alterDistOrig, () => {});
          const alterManual: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN manualDistance INTEGER`;
          store.executeSql(alterManual, () => {});
          const alterFuelActual: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN fuelActual REAL`;
          store.executeSql(alterFuelActual, () => {});
          const alterOverride: string = `ALTER TABLE ${DbHelper.TABLE_NAME} ADD COLUMN fuelPer100Override REAL`;
          store.executeSql(alterOverride, () => {});
          resolve();
        });
      });
    });
  }

  // 新增一条行程记录
  static addRecord(record: DriveRecord): Promise<number> {
    return new Promise<number>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const value: relationalStore.ValuesBucket = {
        'startTime': record.startTime,
        'endTime': record.endTime,
        'distance': record.distance,
        'date': record.date,
        'name': record.name ?? '',
        'drivingDuration': record.drivingDuration ?? 0,
        'segments': record.segments ?? '',
        'segDistances': record.segDistances ?? '',
        'label': record.label ?? '其他',
        'distanceOriginal': record.distanceOriginal ?? 0,
        'manualDistance': record.manualDistance ? 1 : 0,
        'fuelActual': record.fuelActual ?? 0,
        'fuelPer100Override': record.fuelPer100Override ?? 0
      };
      DbHelper.rdbStore.insert(DbHelper.TABLE_NAME, value, (err: BusinessError, rowId: number) => {
        if (err) {
          reject(err);
        } else {
          resolve(rowId);
        }
      });
    });
  }

  // 查询指定时间段的总里程
  static getTotalDistance(startTime: number, endTime: number): Promise<number> {
    return new Promise<number>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const sql: string = `SELECT SUM(distance) as total FROM ${DbHelper.TABLE_NAME} WHERE startTime >= ? AND endTime <= ?`;
      DbHelper.rdbStore.querySql(sql, [startTime, endTime], (err: BusinessError, result: relationalStore.ResultSet) => {
        if (err) {
          reject(err);
          return;
        }
        let total: number = 0;
        if (result.goToFirstRow()) {
          // 直接按第 0 列读取聚合值，避免别名在不同 RDB 版本下取不到列
          total = result.getDouble(0) || 0;
        }
        result.close();
        resolve(Math.round(total * 100) / 100);
      });
    });
  }

  // 查询所有历史行程，按时间倒序
  static getAllRecords(): Promise<DriveRecord[]> {
    return new Promise<DriveRecord[]>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const sql: string = `SELECT * FROM ${DbHelper.TABLE_NAME} ORDER BY startTime DESC`;
      DbHelper.rdbStore.querySql(sql, [], (err: BusinessError, result: relationalStore.ResultSet) => {
        if (err) {
          reject(err);
          return;
        }
        const records: DriveRecord[] = [];
        while (result.goToNextRow()) {
          const nameIndex: number = result.getColumnIndex('name');
          const drivingIndex: number = result.getColumnIndex('drivingDuration');
          const segmentsIndex: number = result.getColumnIndex('segments');
          const segDistIndex: number = result.getColumnIndex('segDistances');
          const labelIndex: number = result.getColumnIndex('label');
          const distOrigIndex: number = result.getColumnIndex('distanceOriginal');
          const manualIndex: number = result.getColumnIndex('manualDistance');
          const fuelActualIndex: number = result.getColumnIndex('fuelActual');
          const overrideIndex: number = result.getColumnIndex('fuelPer100Override');
          records.push({
            id: result.getLong(result.getColumnIndex('id')),
            startTime: result.getLong(result.getColumnIndex('startTime')),
            endTime: result.getLong(result.getColumnIndex('endTime')),
            distance: result.getDouble(result.getColumnIndex('distance')),
            date: result.getString(result.getColumnIndex('date')),
            name: result.getString(nameIndex) || undefined,
            drivingDuration: drivingIndex >= 0 ? result.getLong(drivingIndex) : 0,
            segments: segmentsIndex >= 0 ? result.getString(segmentsIndex) || '' : '',
            segDistances: segDistIndex >= 0 ? result.getString(segDistIndex) || '' : '',
            label: labelIndex >= 0 ? result.getString(labelIndex) || '' : '',
            distanceOriginal: distOrigIndex >= 0 ? result.getDouble(distOrigIndex) : 0,
            manualDistance: manualIndex >= 0 ? result.getLong(manualIndex) === 1 : false,
            fuelActual: fuelActualIndex >= 0 ? result.getDouble(fuelActualIndex) : 0,
            fuelPer100Override: overrideIndex >= 0 ? result.getDouble(overrideIndex) : 0
          });
        }
        result.close();
        resolve(records);
      });
    });
  }

  // 重命名行程
  static updateRecordName(id: number, name: string): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const sql: string = `UPDATE ${DbHelper.TABLE_NAME} SET name = ? WHERE id = ?`;
      DbHelper.rdbStore.executeSql(sql, [name, id], (err: BusinessError) => {
        if (err) {
          reject(err);
        } else {
          resolve();
        }
      });
    });
  }

  // 修改行程标签
  static updateRecordLabel(id: number, label: string): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const values: relationalStore.ValuesBucket = { 'label': label };
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(DbHelper.TABLE_NAME);
      predicates.equalTo('id', id);
      DbHelper.rdbStore.update(values, predicates, (err: BusinessError) => {
        if (err) {
          reject(err);
        } else {
          resolve();
        }
      });
    });
  }

  // 更新手动修正后的里程
  static updateRecordDistance(id: number, distance: number, original: number, manual: boolean): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const values: relationalStore.ValuesBucket = {
        'distance': distance,
        'distanceOriginal': original,
        'manualDistance': manual ? 1 : 0
      };
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(DbHelper.TABLE_NAME);
      predicates.equalTo('id', id);
      DbHelper.rdbStore.update(values, predicates, (err: BusinessError) => {
        if (err) {
          reject(err);
        } else {
          resolve();
        }
      });
    });
  }

  // 更新单条油耗：实际油量升数 与 本条百公里系数（0 表示跟随全局）
  static updateRecordFuel(id: number, fuelActual: number, override: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const values: relationalStore.ValuesBucket = {
        'fuelActual': fuelActual,
        'fuelPer100Override': override
      };
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(DbHelper.TABLE_NAME);
      predicates.equalTo('id', id);
      DbHelper.rdbStore.update(values, predicates, (err: BusinessError) => {
        if (err) {
          reject(err);
        } else {
          resolve();
        }
      });
    });
  }

  // 批量给选中记录套用同一百公里系数（逐条按 equalTo 更新，规避 in 谓词兼容问题）
  static updateRecordsCoefficient(ids: number[], override: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      if (ids.length === 0) {
        resolve();
        return;
      }
      const values: relationalStore.ValuesBucket = { 'fuelPer100Override': override };
      let remaining: number = ids.length;
      let failed: BusinessError | null = null;
      ids.forEach((id: number) => {
        const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(DbHelper.TABLE_NAME);
        predicates.equalTo('id', id);
        DbHelper.rdbStore!.update(values, predicates, (err: BusinessError) => {
          if (err) {
            failed = err;
          }
          remaining--;
          if (remaining === 0) {
            if (failed) {
              reject(failed);
            } else {
              resolve();
            }
          }
        });
      });
    });
  }

  // 删除行程
  static deleteRecord(id: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (DbHelper.rdbStore === null) {
        reject(new Error('数据库未初始化'));
        return;
      }
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(DbHelper.TABLE_NAME);
      predicates.equalTo('id', id);
      DbHelper.rdbStore.delete(predicates, (err: BusinessError) => {
        if (err) {
          reject(err);
        } else {
          resolve();
        }
      });
    });
  }
}

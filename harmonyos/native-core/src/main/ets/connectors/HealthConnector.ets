// HealthConnector.ets — health.daily-summary v2 固定摘要 schema（对齐网关校验）
//
// schemaVersion 2：metrics 固定 13 键，每键 {value, unit, aggregation}；
// 真实数据源（healthStore 采样，无数据则如实 null）：
//   steps=dailyActivities 按天聚合 step.sum（跨天分组累加）
//   heartRate/restingHeartRate/heartRateVariability/oxygenSaturation=窗口内原始样本算术平均
//     （健康库 HR 聚合仅支持 max/min/last，average 只能自算）
//   bodyMass=weight 样本最新一条 bodyWeight，recordedAt=样本时间戳（必须落在窗口内，否则不上报）
//   sleepMinutes/walkingRunningDistance/flightsClimbed/activeEnergy/basalEnergy/
//   exerciseMinutes/respiratoryRate：健康库无对应数据类型，如实 null。

import { healthStore } from '@kit.HealthServiceKit';
import { common } from '@kit.AbilityKit';
import { ConnectorAdapter } from './DeviceConnectors';
import { Logger } from '../common/Logger';

interface MetricRow {
  value: number | null;
  unit: string;
  aggregation: string;
}

interface BodyMassRow {
  value: number | null;
  unit: string;
  aggregation: string;
  recordedAt?: string;
}

interface HealthMetrics {
  steps: MetricRow;
  sleepMinutes: MetricRow;
  walkingRunningDistance: MetricRow;
  flightsClimbed: MetricRow;
  activeEnergy: MetricRow;
  basalEnergy: MetricRow;
  exerciseMinutes: MetricRow;
  heartRate: MetricRow;
  restingHeartRate: MetricRow;
  heartRateVariability: MetricRow;
  oxygenSaturation: MetricRow;
  respiratoryRate: MetricRow;
  bodyMass: BodyMassRow;
}

interface HealthSummary {
  steps: number | null;
  sleepMinutes: number | null;
  schemaVersion: number;
  /** ok=可用；unavailable=服务不可用；no_data_or_permission_required=未授权或无数据（null 不能当作 0） */
  availability: string;
  metrics: HealthMetrics;
  start: string;
  end: string;
  timeZone: string;
  source: string;
}

function localDate(millis: number): string {
  const date: Date = new Date(millis);
  const mm: string = (date.getMonth() + 1).toString().padStart(2, '0');
  const dd: string = date.getDate().toString().padStart(2, '0');
  const yyyy: string = date.getFullYear().toString().padStart(4, '0');
  return mm + '/' + dd + '/' + yyyy;
}

/** 健康摘要：只做固定指标聚合，不导出原始记录 */
class HealthConnector implements ConnectorAdapter {
  id: string = 'health';
  private inited: boolean = false;

  available(): boolean {
    return true;
  }

  async authorize(): Promise<boolean> {
    return true;
  }

  private async ensureInit(): Promise<boolean> {
    if (this.inited) {
      return true;
    }
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context === undefined) {
      return false;
    }
    try {
      await healthStore.init(context);
      this.inited = true;
      return true;
    } catch (err) {
      Logger.warn('health init failed');
      return false;
    }
  }

  /** 步数：dailyActivities 按天聚合 step.sum，跨天分组时累加 */
  private async sumSteps(startMs: number, endMs: number): Promise<number | null> {
    try {
      const scopes: healthStore.AggregateMetricScope[] = ['sum'];
      const metrics: Record<string, healthStore.AggregateMetricScope[]> = {};
      metrics['step'] = scopes;
      const group: healthStore.GroupOption = { unitType: healthStore.GroupUnitType.DAY, duration: 1 };
      const request: healthStore.AggregateRequest = {
        dataType: healthStore.samplePointHelper.dailyActivities.DATA_TYPE,
        metrics: metrics,
        groupBy: group,
        startLocalDate: localDate(startMs),
        endLocalDate: localDate(endMs)
      };
      const results: healthStore.AggregateResult[] = await healthStore.aggregateData(request);
      let total: number = 0;
      let found: boolean = false;
      for (const one of results) {
        const stepRaw: Object | undefined = (one.fields as Record<string, Object>)['step'];
        if (stepRaw === undefined) {
          continue;
        }
        const sumRaw: Object | undefined = (stepRaw as Record<string, Object>)['sum'];
        if (typeof sumRaw === 'number' && Number.isFinite(sumRaw)) {
          total += sumRaw;
          found = true;
        }
      }
      return found ? total : null;
    } catch (err) {
      return null;
    }
  }

  /** 窗口内原始采样点的算术平均（健康库 HR 类聚合不支持 avg，只能自算） */
  private async readAverage(type: healthStore.DataType, field: string, startMs: number, endMs: number): Promise<number | null> {
    try {
      const request: healthStore.SamplePointReadRequest = {
        samplePointDataType: type,
        startTime: startMs,
        endTime: endMs
      };
      const points: healthStore.SamplePoint[] = await healthStore.readData(request);
      let total: number = 0;
      let count: number = 0;
      for (const one of points) {
        const raw: Object | undefined = (one.fields as Record<string, Object>)[field];
        if (typeof raw === 'number' && Number.isFinite(raw) && raw >= 0) {
          total += raw;
          count += 1;
        }
      }
      return count > 0 ? total / count : null;
    } catch (err) {
      return null;
    }
  }

  /** 最新体重：value + recordedAt（样本时间戳必须落在窗口内，否则宁可不上报） */
  private async latestWeight(startMs: number, endMs: number): Promise<BodyMassRow> {
    const row: BodyMassRow = { value: null, unit: 'kg', aggregation: 'latest' };
    try {
      const request: healthStore.SamplePointReadRequest = {
        samplePointDataType: healthStore.samplePointHelper.weight.DATA_TYPE,
        startTime: startMs,
        endTime: endMs
      };
      const points: healthStore.SamplePoint[] = await healthStore.readData(request);
      let best: healthStore.SamplePoint | undefined = undefined;
      for (const one of points) {
        if (best === undefined || one.endTime > best.endTime) {
          best = one;
        }
      }
      if (best === undefined) {
        return row;
      }
      const raw: Object | undefined = (best.fields as Record<string, Object>)['bodyWeight'];
      if (typeof raw !== 'number' || !Number.isFinite(raw) || raw <= 0) {
        return row;
      }
      let stamp: number = -1;
      if (best.endTime >= startMs && best.endTime <= endMs) {
        stamp = best.endTime;
      } else if (best.startTime >= startMs && best.startTime <= endMs) {
        stamp = best.startTime;
      }
      if (stamp < 0) {
        return row;
      }
      row.value = raw;
      row.recordedAt = new Date(stamp).toISOString();
      return row;
    } catch (err) {
      return row;
    }
  }

  async invoke(tool: string, args: Record<string, Object>): Promise<Object> {
    if (tool !== 'health.daily-summary') {
      throw new Error('tool_unsupported');
    }
    const start: string = String(args.start);
    const end: string = String(args.end);
    const timeZone: string = String(args.timeZone);
    const startMs: number = Date.parse(start);
    const endMs: number = Date.parse(end);
    if (!Number.isFinite(startMs) || !Number.isFinite(endMs) || endMs <= startMs) {
      throw new Error('invalid_request');
    }
    const initOk: boolean = await this.ensureInit();
    const steps: number | null = await this.sumSteps(startMs, endMs);
    const heartRate: number | null =
      await this.readAverage(healthStore.samplePointHelper.heartRate.DATA_TYPE, 'bpm', startMs, endMs);
    const restingHeartRate: number | null =
      await this.readAverage(healthStore.samplePointHelper.restingHeartRate.DATA_TYPE, 'restBpm', startMs, endMs);
    const hrv: number | null =
      await this.readAverage(healthStore.samplePointHelper.heartRateVariability.DATA_TYPE, 'heartRateVariabilityRMSSD', startMs, endMs);
    let oxygen: number | null =
      await this.readAverage(healthStore.samplePointHelper.bloodOxygenSaturation.DATA_TYPE, 'spo2', startMs, endMs);
    if (oxygen !== null && oxygen > 100) {
      oxygen = null;
    }
    const bodyMass: BodyMassRow = await this.latestWeight(startMs, endMs);
    const metrics: HealthMetrics = {
      steps: { value: steps, unit: 'count', aggregation: 'sum' },
      sleepMinutes: { value: null, unit: 'min', aggregation: 'union-duration' },
      walkingRunningDistance: { value: null, unit: 'm', aggregation: 'sum' },
      flightsClimbed: { value: null, unit: 'count', aggregation: 'sum' },
      activeEnergy: { value: null, unit: 'kcal', aggregation: 'sum' },
      basalEnergy: { value: null, unit: 'kcal', aggregation: 'sum' },
      exerciseMinutes: { value: null, unit: 'min', aggregation: 'sum' },
      heartRate: { value: heartRate, unit: 'bpm', aggregation: 'average' },
      restingHeartRate: { value: restingHeartRate, unit: 'bpm', aggregation: 'average' },
      heartRateVariability: { value: hrv, unit: 'ms', aggregation: 'average' },
      oxygenSaturation: { value: oxygen, unit: '%', aggregation: 'average' },
      respiratoryRate: { value: null, unit: 'breaths/min', aggregation: 'average' },
      bodyMass: bodyMass
    };
    const anyData: boolean = steps !== null || heartRate !== null || restingHeartRate !== null ||
      hrv !== null || oxygen !== null || bodyMass.value !== null;
    // 服务未初始化/未授权/无数据时不能用 null 冒充「0」或成功；availability 让模型如实说明
    const availability: string = !initOk ? 'unavailable'
      : (anyData ? 'ok' : 'no_data_or_permission_required');
    const summary: HealthSummary = {
      steps: steps,
      sleepMinutes: null,
      schemaVersion: 2,
      availability: availability,
      metrics: metrics,
      start: start,
      end: end,
      timeZone: timeZone,
      // v2 固定摘要 schema：不能再用 'harmonyos-health'（网关把它当旧版 6 指标结构校验会拒绝）
      source: 'harmonyos-health-v2'
    };
    return summary as Object;
  }

  cancel(invocationId: string): void {
  }
}

export const healthConnector: HealthConnector = new HealthConnector();

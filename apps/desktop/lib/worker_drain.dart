import 'src/rust/api/personal_supply.dart' show SupplyPage;

/// This summarizes the current account page. It cannot certify that the
/// selected local executable is the worker or that its process has exited.
enum WorkerDrain {
  unverified('尚未核实设备状态。请在供给面板授权查询。'),
  partial('设备有多页，请逐页核对。无法确认所有设备都已排空。'),
  none('账户没有已登记的设备，无法判断本机进程状态。'),
  accepting('仍允许接单。请先在供给面板确认排空操作。'),
  pending('仍有待确认或执行中的任务，请等待任务结束。'),
  reclaiming('正在停止任务，等待资源回收确认。'),
  stale('设备连接或占用状态未确认，请重新查询。'),
  paused('已暂停新接单，当前无待处理任务。独立进程可能仍在运行。'),
  drained('已要求排空，当前全部设备均无待处理任务。独立进程可能仍在运行。');

  const WorkerDrain(this.label);
  final String label;
}

WorkerDrain observeDrain(SupplyPage? page, Duration age, {String? after}) {
  if (page == null ||
      age.isNegative ||
      age >= const Duration(seconds: 7) ||
      !const {
        'supply:read',
        'supply:manage',
        'supply:interrupt',
        'supply:settings',
      }.contains(page.scope)) {
    return WorkerDrain.unverified;
  }
  final devices = page.data;
  if (devices.any((d) => d.occupancy == 'stopping')) {
    return WorkerDrain.reclaiming;
  }
  if (devices.any(
    (d) => d.occupancy == 'running' || d.occupancy == 'offered',
  )) {
    return WorkerDrain.pending;
  }
  if (after != null || page.nextCursor != null) return WorkerDrain.partial;
  if (devices.isEmpty) return WorkerDrain.none;
  if (devices.any(
    (d) =>
        d.connection != 'live' ||
        d.nodeState != 'online' ||
        d.occupancy != 'idle',
  )) {
    return WorkerDrain.stale;
  }
  if (devices.any((d) => d.mode == 'enabled' || d.ready)) {
    return WorkerDrain.accepting;
  }
  if (devices.any((d) => d.mode != 'draining' && d.mode != 'paused')) {
    return WorkerDrain.stale;
  }
  return devices.every((d) => d.mode == 'draining')
      ? WorkerDrain.drained
      : WorkerDrain.paused;
}

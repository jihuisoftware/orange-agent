// A locally pending delivery and an authenticated unknown outcome must
// never offer the same actions. Only the latter can be cleared on the peer.
String? taskStateLabel(String phase) => switch (phase) {
  'unconfirmed' => '尚未收到回执',
  'unknown' => '结果未知',
  'delete_pending' => '删除待确认',
  'cancel_pending' => '取消待确认',
  _ => null,
};

String? taskGuidance(String phase) => switch (phase) {
  'unconfirmed' => '尚未确认原设备是否接收。请按原编号查询，不会再次发送问题。',
  'unknown' => '原设备无法确认执行结果。不会自动重跑。如需再试，请新建任务并单独批准。',
  'delete_pending' => '删除尚未确认，回答已隐藏。可查询原任务或再次批准删除。',
  'cancel_pending' => '取消尚未确认。请在原设备上核对是否已停止。',
  _ => null,
};

String? taskDeleteLabel(String phase) => switch (phase) {
  'unknown' => '清除任务内容',
  'delete_pending' => '再次请求删除',
  'completed' || 'expired' || 'cancelled' || 'failed' => '删除回答',
  _ => null,
};

String taskDeleteTitle(String phase) => switch (phase) {
  'unknown' => '清除原设备上的任务内容？',
  'delete_pending' => '再次向原设备请求删除？',
  _ => '删除设备上的回答？',
};

String taskDeleteDetail(String id) => '仅处理原任务，编号保留以防重复执行。删除后无法恢复内容。\n$id';

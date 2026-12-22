String phaseLabel(String phase) => switch (phase) {
  'paused' => '已暂停',
  'pause_pending' => '等待当前步骤结束',
  'ready' => '等待继续',
  'model_pending' => '模型处理中',
  'tools_pending' => '工具请求待处理',
  'awaiting_user' => '等待你的回答',
  'completed' => '已完成',
  'cancelled' => '已停止',
  'limited' => '已达到限制',
  'failed' => '执行失败',
  'recovery_required' => '需要核对未确认的执行',
  _ => '未知状态，已停止推进',
};

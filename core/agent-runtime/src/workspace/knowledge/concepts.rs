//! Offline bilingual concepts. No derived index survives an access check.
//! Exact terms still work when the question falls outside the vocabulary.
use std::collections::BTreeSet;
pub(super) const GROUPS: &[&[&str]] = &[
    &[
        "回退",
        "回滚",
        "撤销变更",
        "恢复原版",
        "rollback",
        "roll back",
        "revert",
        "undo",
    ],
    &[
        "编译",
        "构建",
        "编译器",
        "compile",
        "compiler",
        "compilation",
        "build",
    ],
    &[
        "回归",
        "复测",
        "单测",
        "测试",
        "用例",
        "regression",
        "retest",
        "tests",
        "testing",
        "unittest",
    ],
    &[
        "错误",
        "故障",
        "报错",
        "异常",
        "失败",
        "崩溃",
        "error",
        "failure",
        "failed",
        "exception",
        "crash",
    ],
    &[
        "修复", "修正", "纠错", "排错", "repair", "debug", "fix", "patch",
    ],
    &[
        "权限",
        "访问许可",
        "授权",
        "permission",
        "permissions",
        "authorize",
        "authorization",
        "consent",
    ],
    &[
        "撤权",
        "收回权限",
        "取消授权",
        "revocation",
        "revoke",
        "revoked",
    ],
    &[
        "断连",
        "掉线",
        "断网",
        "离线",
        "失联",
        "offline",
        "disconnected",
        "disconnect",
    ],
    &["重试", "再次尝试", "retry", "retries", "retrying"],
    &[
        "恢复任务",
        "断点续跑",
        "继续执行",
        "检查点",
        "checkpoint",
        "resume",
        "resuming",
    ],
    &["配对", "绑定设备", "pairing", "pair", "paired"],
    &["显存", "vram", "gpu memory", "video memory"],
    &["显卡", "图形处理器", "gpu", "graphics card"],
    &["推理", "生成回答", "inference", "generation"],
    &["响应时间", "延迟", "耗时", "latency", "response time"],
    &[
        "并发",
        "并行",
        "同时运行",
        "concurrency",
        "parallel",
        "concurrent",
    ],
    &["排队", "队列", "调度", "queue", "scheduler", "scheduling"],
    &[
        "冲突",
        "合并失败",
        "conflicts",
        "conflict",
        "merge conflict",
    ],
    &["备份", "副本", "backup", "backups", "snapshot"],
    &[
        "文档",
        "资料",
        "说明书",
        "文稿",
        "documentation",
        "document",
        "documents",
        "manual",
    ],
    &[
        "表格",
        "工作表",
        "电子表格",
        "spreadsheet",
        "worksheet",
        "csv",
        "xlsx",
    ],
    &["导出", "另存为", "export", "save as"],
    &[
        "发版",
        "发布",
        "发行",
        "打包",
        "release",
        "packaging",
        "distribution",
    ],
    &[
        "部署",
        "安装",
        "安装包",
        "setup",
        "install",
        "deployment",
        "deploy",
    ],
    &[
        "花费", "支出", "费用", "成本", "预算", "cost", "expense", "budget", "spending",
    ],
    &["退款", "退回款项", "refund", "refunds"],
    &["会议", "开会", "例会", "meeting", "meetings", "conference"],
    &[
        "周报",
        "每周总结",
        "本周总结",
        "weekly report",
        "weekly update",
    ],
    &["截止", "到期", "期限", "deadline", "due date", "expiry"],
    &[
        "偏好",
        "惯例",
        "习惯",
        "preference",
        "preferences",
        "convention",
    ],
];

fn matches(text: &str, alias: &str) -> bool {
    if !alias.is_ascii() {
        return text.contains(alias);
    }
    let word = |c: u8| c.is_ascii_alphanumeric() || c == b'_';
    text.match_indices(alias).any(|(at, _)| {
        (at == 0 || !word(text.as_bytes()[at - 1]))
            && text
                .as_bytes()
                .get(at + alias.len())
                .is_none_or(|c| !word(*c))
    })
}
pub(super) fn vector(text: &str) -> u64 {
    GROUPS.iter().enumerate().fold(0, |v, (i, aliases)| {
        if aliases.iter().any(|a| matches(text, a)) {
            v | (1u64 << i)
        } else {
            v
        }
    })
}
pub struct Query(u64);
impl Query {
    pub fn new(text: &str) -> Self {
        Self(vector(&text.to_ascii_lowercase()))
    }
    pub fn score(&self, text: &str) -> usize {
        if self.0 == 0 {
            return 0;
        }
        let other = vector(text);
        let overlap = (self.0 & other).count_ones() as usize;
        24 * overlap / ((self.0 | other).count_ones() as usize)
    }
    pub fn anchors(&self, terms: &BTreeSet<String>, text: &str) -> BTreeSet<String> {
        let mut anchors = terms.clone();
        let lower = text.to_ascii_lowercase();
        for (i, aliases) in GROUPS.iter().enumerate() {
            if self.0 & (1 << i) != 0 {
                for alias in *aliases {
                    if matches(&lower, alias) {
                        anchors.insert((*alias).to_owned());
                    }
                }
            }
        }
        anchors
    }
}

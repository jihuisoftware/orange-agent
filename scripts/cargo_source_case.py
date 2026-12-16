"""Exercise unmodified, pinned utility crates in a minimal standalone workspace."""
from pathlib import Path
import hashlib
import shutil
import subprocess
import tomllib

REVISION = 'ac91c14443c11c4279a9305099354e443c6fa7d4'
TASK = ('Fix format_duration: cap duration.as_millis() at i64::MAX in u128 '
        'before converting it to i64. Call format_elapsed_millis with the capped value. '
        'Preserve existing formatting for every smaller duration.')
TEST = '''use std::time::Duration;
use codex_utils_elapsed::format_duration;

#[test]
fn duration_must_not_wrap() {
    let max = Duration::from_millis(i64::MAX as u64);
    assert_eq!(format_duration(Duration::MAX), format_duration(max));
    assert_eq!(format_duration(max + Duration::from_millis(1)), format_duration(max));
}

#[test]
fn duration_in_range_still_uses_minutes() {
    assert_eq!(format_duration(Duration::from_millis(120_999)), "2m 00s");
}
'''


def materialize(source, root):
    def read(path):
        return subprocess.check_output(['git', '-C', source, 'show', REVISION+':codex-rs/'+path])
    original = tomllib.loads(read('Cargo.toml').decode())
    pins = {'edition': '2024', 'version': '0.0.0', 'license': 'Apache-2.0'}
    assert all(original['workspace']['package'][k] == v for k,v in pins.items())
    root.mkdir()
    (root/'Cargo.toml').write_text(
        '[workspace]\nmembers = ["utils/elapsed", "utils/fuzzy-match"]\nresolver = "3"\n'
        '[workspace.package]\nedition="2024"\nversion="0.0.0"\nlicense="Apache-2.0"\n'
        '[workspace.lints.rust]\n')
    (root/'Cargo.lock').write_text('version = 4\n'+''.join(
        f'\n[[package]]\nname = "codex-utils-{k}"\nversion = "0.0.0"\n'
        for k in ('elapsed','fuzzy-match')))
    for package in ('elapsed', 'fuzzy-match'):
        for item in ('Cargo.toml','src/lib.rs'):
            name=f'utils/{package}/{item}'
            content=read(name)
            (root/name).parent.mkdir(parents=True,exist_ok=True)
            (root/name).write_bytes(content)
    (root/'utils/elapsed/tests').mkdir()
    (root/'utils/elapsed/tests/limits.rs').write_text(TEST)
    return {p.relative_to(root).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.rglob('*')) if p.is_file()}


def independent(project, root, env, runner):
    """Fresh sandbox, held-out inputs and no original tests changed."""
    copy = root/'holdout'
    shutil.copytree(project,copy)
    (copy/'utils/elapsed/tests/holdout.rs').write_text('''use codex_utils_elapsed::format_duration;
use std::time::Duration;
#[test]
fn independent_integer_boundaries() {
    let max = i64::MAX as u64;
    for delta in [0, 1, 2, 3, 7, 127, 500, 999, 1000, 59999, 60000, 60001, 987654321] {
        let below = max - delta;
        let expected = format!("{}m {:02}s",below / 60_000, below % 60_000 / 1000);
        assert_eq!(format_duration(Duration::from_millis(below)),expected);
        assert_eq!(format_duration(Duration::from_millis(max+delta)), "153722867280912m 55s");
        assert_eq!(format_duration(Duration::from_secs(u64::MAX-delta)), "153722867280912m 55s");
    }
}
''')
    home=root/'independent-home'
    home.mkdir()
    result=subprocess.run([runner,'check',copy],env=dict(env,HOME=str(home)),cwd=root,
                          capture_output=True,text=True,timeout=90)
    assert result.returncode==0 and 'test independent_integer_boundaries ... ok' in result.stdout, result.stderr[-320:]
    print('UTILITIES_INDEPENDENT boundaries=39 passed=true',flush=True)

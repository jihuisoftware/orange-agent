//! Run real flutter_test cases without Flutter's interactive test server.
//! No dependency resolution, repository hooks, writable SDK or network.
//! The trusted SDK/cache are selected by the operator, never the checkout.
use super::*;
use serde_json::json;

#[derive(Deserialize)]
struct Pins {
    packages: BTreeMap<String, (String, String)>,
    tools: BTreeMap<String, String>,
    lock: String,
}

struct Toolchain {
    engine: PathBuf,
    sdk: PathBuf,
    libs: Vec<PathBuf>,
    config: Vec<u8>,
}

fn trusted(base: &Path, name: &str) -> Result<PathBuf> {
    let path = base.join(name);
    if !path.starts_with(base) || path.canonicalize()? != path {
        return Err("linked SDK or package input".into());
    }
    Ok(path)
}
fn file_uri(dir: &Path) -> Result<String> {
    let text = dir.to_str().ok_or("invalid SDK path")?;
    let mut uri = String::from("file://");
    for b in text.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
            uri.push(b as char)
        } else {
            uri.push_str(&format!("%{b:02X}"))
        }
    }
    uri.push('/');
    Ok(uri)
}
impl Toolchain {
    fn resolve(files: &Files) -> Result<Self> {
        let p: Pins = serde_json::from_str(include_str!("flutter.lock.json"))?;
        if digest(&files["pubspec.lock"]) != p.lock {
            return Err("unsupported Flutter lock; no packages installed".into());
        }
        let name = scope::app_name(&files["pubspec.yaml"]).ok_or("invalid package name")?;
        if p.packages.contains_key(name) {
            return Err("ambiguous package name".into());
        }
        let dart = tool("ORANGE_DART", "dart")?;
        let sdk = dart
            .ancestors()
            .nth(5)
            .ok_or("missing Flutter SDK")?
            .to_path_buf();
        if !sdk.is_absolute()
            || sdk.parent().is_none()
            || dart != sdk.join("bin/cache/dart-sdk/bin/dart")
        {
            return Err("use the pinned Flutter SDK dart binary".into());
        }
        let cache = PathBuf::from(env::var_os("PUB_CACHE").ok_or("missing trusted PUB_CACHE")?);
        if !cache.is_absolute() {
            return Err("absolute PUB_CACHE required".into());
        }
        let cache = cache.canonicalize()?;
        for (part, sha) in p.tools {
            let path = trusted(&sdk, &part)?;
            if !path.is_file()
                || path.metadata()?.len() > 256 * 1024 * 1024
                || digest(fs::read(path)?) != sha
            {
                return Err("Flutter engine pin mismatch".into());
            }
        }
        let engine = trusted(&sdk, "bin/cache/artifacts/engine")?;
        let mut libs = vec![engine.clone()];
        let mut packages =
            vec![json!({"name":name,"rootUri":"./","packageUri":"lib/","languageVersion":"3.13"})];
        for (key, (path, language)) in p.packages {
            let dir = if let Some(s) = path.strip_prefix("sdk/") {
                trusted(&sdk, s)?
            } else {
                trusted(
                    &cache,
                    path.strip_prefix("pub/").ok_or("invalid package pin")?,
                )?
            };
            libs.push(trusted(&dir, "lib")?);
            packages.push(json!({"name":key,"rootUri":file_uri(&dir)?,"packageUri":"lib/","languageVersion":language}));
        }
        let config = serde_json::to_vec(&json!({"configVersion":2,"packages":packages}))?;
        Ok(Self {
            engine,
            sdk,
            libs,
            config,
        })
    }

    fn run(&self, files: &Files, entry: &str) -> Result<(Run, String)> {
        let tmp = tempfile::tempdir_in("/private/tmp")?;
        let work = tmp.path();
        materialize(work, files)?;
        let config = work.join("packages.json");
        let kernel = work.join("suite.dill");
        fs::write(&config, &self.config)?;
        let token = format!("OA-{}", uuid::Uuid::new_v4());
        let main = include_str!("flutter_entry.dart.in")
            .replace("__ENTRY__", entry)
            .replace("__TOKEN__", &token);
        let harness = work.join("entry.dart");
        fs::write(&harness, &main)?;
        let sdk = self.engine.join("common/flutter_patched_sdk");
        let native = self.engine.join("darwin-x64");
        let packages = format!("--packages={}", config.display());
        let compile = run_scoped(
            work,
            &self.sdk.join("bin/cache/dart-sdk/bin/dartaotruntime"),
            &[
                native
                    .join("frontend_server_aot.dart.snapshot")
                    .to_str()
                    .ok_or("bad SDK path")?,
                "--sdk-root",
                &format!("{}/", sdk.display()),
                "--target=flutter",
                "--no-link-platform",
                &packages,
                &format!("--output-dill={}", kernel.display()),
                "--enable-asserts",
                harness.to_str().ok_or("bad test path")?,
            ],
            false,
            Some(&self.libs),
        )?;
        let check = || -> Result<()> {
            let tests = files
                .keys()
                .filter(|p| scope::test(p))
                .cloned()
                .collect::<Vec<_>>();
            let actual = workset::read_inputs(work, &tests)?;
            if actual != *files
                || fs::read(&config)? != self.config
                || fs::read(&harness)? != main.as_bytes()
            {
                return Err("test changed isolated files".into());
            }
            Ok(())
        };
        if !compile.ok {
            return Err(format!("Flutter compilation failed\n{}", summarize(&compile.log)).into());
        }
        check()?;
        let meta = kernel.symlink_metadata()?;
        if !meta.is_file() || meta.nlink() != 1 || meta.len() == 0 || meta.len() > 256 * 1024 * 1024
        {
            return Err("invalid kernel".into());
        }
        // flutter_tester needs the tester-specific Material shader variants.
        // Build them from the pinned SDK, not an existing app build directory.
        let assets = work.join("assets");
        let shaders = assets.join("shaders");
        fs::create_dir_all(&shaders)?;
        let source = self.sdk.join("packages/flutter/lib/src/material/shaders");
        for name in ["ink_sparkle.frag", "stretch_effect.frag"] {
            let target = shaders.join(name);
            let shader = run_scoped(
                work,
                &native.join("impellerc"),
                &[
                    "--sksl",
                    "--runtime-stage-vulkan",
                    "--iplr",
                    &format!("--sl={}", target.display()),
                    &format!("--spirv={}.spirv", target.display()),
                    &format!("--input={}", source.join(name).display()),
                    "--input-type=frag",
                    &format!("--include={}", source.display()),
                    &format!("--include={}", native.join("shader_lib").display()),
                ],
                false,
                Some(std::slice::from_ref(&source)),
            )?;
            if !shader.ok || !target.is_file() {
                return Err(
                    format!("Flutter shader build failed\n{}", summarize(&shader.log)).into(),
                );
            }
        }
        let output = run_scoped(
            work,
            &native.join("flutter_tester"),
            &[
                "--disable-vm-service",
                &format!(
                    "--icu-data-file-path={}",
                    native.join("icudtl.dat").display()
                ),
                "--enable-checked-mode",
                "--verify-entry-points",
                "--enable-software-rendering",
                "--skia-deterministic-rendering",
                "--non-interactive",
                "--use-test-fonts",
                "--disable-asset-fonts",
                &format!("--flutter-assets-dir={}", assets.display()),
                &packages,
                kernel.to_str().ok_or("bad kernel path")?,
            ],
            false,
            Some(&[]),
        )?;
        check()?;
        Ok((output, token))
    }
}

fn results(run: Run, token: &str, entry: &str, out: &mut Outcome) -> Result<()> {
    let marker = format!("{token} ");
    let mut end = None;
    let first = out.cases.len();
    let failed = out.failed;
    for line in run.log.lines() {
        let Some(data) = line.strip_prefix(&marker) else {
            out.diagnostics.push_str(line);
            out.diagnostics.push('\n');
            continue;
        };
        if end.is_some() {
            return Err("extra test records".into());
        }
        if let Ok(n) = data.parse::<usize>() {
            end = Some(n);
            continue;
        }
        let (name, ok): (String, bool) = serde_json::from_str(data)?;
        if name.trim().is_empty() || name.len() > 512 || !safe_text(&name) {
            return Err("invalid Flutter test identity".into());
        }
        let id = format!("{entry}::{name}");
        if ok {
            out.passed += 1;
        } else {
            out.failed += 1;
        }
        out.cases.push((id, ok));
    }
    let count = out.cases.len() - first;
    if count == 0
        || end != Some(count)
        || run.status != Some(i32::from(out.failed != failed))
        || out.cases.len() > 10000
    {
        return Err(format!("incomplete Flutter test run\n{}", summarize(&run.log)).into());
    }
    Ok(())
}

pub(crate) fn verify(input: &Files) -> Result<Outcome> {
    let prefix = scope::prefix(input.keys()).ok_or("invalid test selection")?;
    let files: Files = input
        .iter()
        .map(|(path, text)| (path[prefix.len()..].to_owned(), text.clone()))
        .collect();
    let tools = Toolchain::resolve(&files)?;
    let mut out = Outcome {
        passed: 0,
        failed: 0,
        cases: vec![],
        diagnostics: String::new(),
    };
    for entry in files.keys().filter(|p| scope::test(p)) {
        desk::guard()?;
        let (run, token) = tools.run(&files, entry)?;
        results(run, &token, &format!("{prefix}{entry}"), &mut out)?;
    }
    out.diagnostics = summarize(&out.diagnostics);
    coding::suite(&out)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_partial_missing_duplicate_and_forged_records() {
        for (log, status) in [
            ("OA-RESULT [\"x\",true]\nOA-RESULT 1", 0),
            ("nonce [\"x\",true]", 0),
            ("nonce [\"x\",true]\nnonce 1\nnonce 1", 0),
            ("nonce [\"x\",true]\nnonce 1", 1),
            ("nonce [\"x\",false]\nnonce 1", 0),
            ("nonce [\"x\",true]\nnonce [\"x\",true]\nnonce 2", 0),
            ("nonce 0", 0),
        ] {
            let mut out = Outcome {
                passed: 0,
                failed: 0,
                cases: vec![],
                diagnostics: String::new(),
            };
            let run = Run {
                status: Some(status),
                ok: status == 0,
                log: log.into(),
            };
            assert!(
                results(run, "nonce", "test/source_test.dart", &mut out)
                    .and_then(|()| coding::suite(&out))
                    .is_err(),
                "{log}"
            );
        }
    }
}

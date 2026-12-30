//! Session opened explicitly by the project owner, never by workspace content.
//! All tool calls and write barriers are synchronous on the command thread.
use super::*;
use std::{
    cell::RefCell,
    net::{Ipv4Addr, TcpListener},
    time::{Duration, Instant},
};
use wire::{Binding, Envelope, Reply, Request, Wire};

struct Session {
    wire: Wire,
    root: PathBuf,
    identity: Vec<u8>,
    goal: Option<Binding>,
}
thread_local! {
    static ACTIVE: RefCell<Option<Session>> = const { RefCell::new(None) };
}
/// CLI approval is handled by the explicit digest command. A connected
/// desktop additionally has to answer each barrier with live grants.
pub(super) fn guard() -> Result<()> {
    ACTIVE.with_borrow_mut(|slot| {
        if let Some(s) = slot {
            if wire::identity(&s.root)? != s.identity {
                return Err("directory changed".into());
            }
            s.wire.send(&Reply::<Report>::Guard)?;
            if !s.wire.receive::<bool>(Duration::from_secs(5), 64)? {
                return Err("access released".into());
            }
        }
        Ok(())
    })
}

pub(super) fn owner() -> Option<String> {
    ACTIVE.with_borrow(|s| s.as_ref()?.goal.as_ref().map(|g| g.id.clone()))
}
pub(super) fn before_test(initial: &Files) -> Result<()> {
    ACTIVE.with_borrow(|s| {
        if let Some(expected) = s
            .as_ref()
            .and_then(|s| s.goal.as_ref())
            .and_then(|g| g.snapshot.as_ref())
            && digest(serde_json::to_vec(&hashes(initial))?) != *expected
        {
            return Err("stale change".into());
        }
        Ok(())
    })
}
pub(super) fn before_model() -> Result<()> {
    ACTIVE.with_borrow_mut(|slot| {
        if let Some(s) = slot {
            s.wire.send(&Reply::<Report>::Model)?;
            if !s.wire.receive::<bool>(Duration::from_secs(5), 64)? {
                return Err("model budget exhausted".into());
            }
        }
        Ok(())
    })
}
pub(super) fn compare_suite(out: &Outcome) -> Result<()> {
    ACTIVE.with_borrow(|s| {
        if let Some(expected) = s
            .as_ref()
            .and_then(|s| s.goal.as_ref())
            .and_then(|g| g.suite.as_ref())
            && coding::suite(out).as_ref().ok() != Some(expected)
        {
            return Err("stale change".into());
        }
        Ok(())
    })
}
fn case_hints(report: &Report) -> Vec<(String, bool)> {
    let cases = &report.baseline.cases;
    if report.baseline.failed == 0 || cases.len() > wire::MAX_CASE_HINTS {
        return vec![];
    }
    cases
        .iter()
        .map(|(name, passed)| (wire::case_id(&report.language, name), *passed))
        .collect()
}

fn completion(report: Report, trial: Vec<wire::CaseDelta>) -> Result<Reply<Report>> {
    let suite = if (report.phase == "checked"
        || report.version == SOURCE_REPORT && report.phase == "unresolved")
        && !report.compilation_blocked()
    {
        Some(coding::suite(&report.baseline)?)
    } else {
        None
    };
    let hints = if suite.is_some() {
        case_hints(&report)
    } else {
        vec![]
    };
    Ok(Reply::Done(report, suite, hints, trial))
}
fn operate(
    root: &Path,
    lang: &str,
    req: Request,
    previous: &mut Option<(String, String)>,
    coder: bool,
    trial: &mut Vec<wire::CaseDelta>,
) -> Result<Report> {
    guard()?;
    let state = changes::State::open(root)?;
    let last = previous.take();
    let report = match req {
        Request::CompareHead | Request::IndexedSourceHead | Request::Assess { .. } => {
            return Err("review must be read-only".into());
        }
        Request::FlutterSet {
            test_keys,
            snapshot,
            patch,
        } => {
            let tests = workset::test_paths(root, &test_keys)?;
            let before = workset::read_inputs(root, &tests)?;
            if scope::snapshot(&hashes(&before)) != snapshot {
                return Err("stale change".into());
            }
            match patch {
                Some(p) if p.snapshot == snapshot => workset::propose(root, &state, &tests, p)?,
                Some(_) => return Err("stale change".into()),
                None => workset::check_pinned(root, &before)?,
            }
        }
        Request::CompilePatch {
            snapshot,
            diagnostic,
            edits,
        } => {
            if owner().is_some() {
                return Err("not a goal action".into());
            }
            let before = read_tree(root, lang)?;
            let files = hashes(&before);
            if scope::snapshot(&files) != snapshot {
                return Err("stale change".into());
            }
            before_test(&before)?;
            let (baseline, issues) = runner::compiler::inspect(&before, lang)?;
            if issues.is_empty() || digest(&baseline.diagnostics) != diagnostic {
                return Err("stale change".into());
            }
            let (candidate, attempts, verified) = repair::reviewed(&before, lang, None, &edits)?;
            let mut report = Report {
                version: BUILD_REPORT,
                language: lang.into(),
                phase: "unresolved".into(),
                files,
                baseline,
                scoped_suite: verified.as_ref().map(coding::suite).transpose()?,
                verified,
                attempts,
                diff: String::new(),
                receipt: None,
                coding: None,
            };
            if report.verified.is_some() {
                state.propose(root, &before, &candidate, &mut report)?;
            }
            report
        }
        Request::Repair {
            guided,
            snapshot,
            suite,
            passed,
            failed,
            edits,
        } => {
            if owner().is_some()
                || !(matches!(lang, "rust" | "dart") || script_manifest(lang).is_some())
                || !orange_protocol::valid_digest(&suite)
            {
                return Err("unsupported repair scope".into());
            }
            let before = read_tree(root, lang)?;
            let files = hashes(&before);
            if scope::snapshot(&files) != snapshot {
                return Err("stale change".into());
            }
            before_test(&before)?;
            let baseline = runner::verify(&before, lang)?;
            if baseline.failed == 0
                || (baseline.passed, baseline.failed) != (passed, failed)
                || coding::suite(&baseline)? != suite
            {
                return Err("test selection changed".into());
            }
            let (candidate, attempts, verified) = match edits {
                Some(items) if guided => {
                    let (candidate, count, observation) =
                        repair::refine(&before, lang, &baseline, &items)?;
                    if let Some(ref observed) = observation {
                        *trial = repair::case_delta(lang, &baseline, observed)?;
                    }
                    (candidate, count, observation.filter(Outcome::success))
                }
                Some(items) => repair::reviewed(&before, lang, Some(&suite), &items)?,
                None if guided => repair::guided(&before, lang, &baseline)?,
                None => search(&before, lang, &baseline)?,
            };
            let mut report = Report {
                version: SOURCE_REPORT,
                scoped_suite: Some(suite),
                language: lang.into(),
                phase: "unresolved".into(),
                files,
                baseline,
                verified,
                attempts,
                diff: String::new(),
                receipt: None,
                coding: None,
            };
            if report.verified.is_some() {
                state.propose(root, &before, &candidate, &mut report)?;
            }
            report
        }
        Request::Review => state.review(root)?,
        Request::Check => preview(root, lang, &state, "check", None, Default::default())?,
        Request::Code { input } if coder => preview(
            root,
            lang,
            &state,
            "code",
            Some(coding::goal(&input)?),
            Default::default(),
        )?,
        Request::Create { input } if coder => {
            let (goal, request) = coding::create::parse(&input)?;
            preview(root, lang, &state, "create", Some(goal), request)?
        }
        Request::Code { .. } | Request::Create { .. } => return Err("no model".into()),
        Request::Apply { ref fingerprint } | Request::Rollback { ref fingerprint } => {
            let review = state.review(root)?;
            let undo = matches!(req, Request::Rollback { .. });
            let (shown, journal) = last.ok_or("stale change")?;
            if shown != *fingerprint
                || digest(serde_json::to_vec(&review)?) != journal
                || review.phase != if undo { "applied" } else { "proposed" }
            {
                return Err("stale change".into());
            }
            state.publish(
                root,
                lang,
                review.receipt.as_deref().ok_or("no receipt")?,
                if undo {
                    changes::Action::Rollback
                } else {
                    changes::Action::Apply
                },
            )?
        }
    };
    guard()?;
    if !report.valid()
        || (report.language != lang && report.version != scope::VERSION)
        || hashes(&workset::current(root, &report)?) != report.files
    {
        return Err("stale change".into());
    }
    // Bind the next approval to the exact private record, including the
    // single-use receipt. The workspace report file is never consulted.
    if matches!(report.phase.as_str(), "proposed" | "applied") {
        let saved = state.review(root)?;
        if report.diff != saved.diff
            || report.receipt != saved.receipt
            || report.files != saved.files
        {
            return Err("stale change".into());
        }
        *previous = Some((
            digest(serde_json::to_vec(&report)?),
            digest(serde_json::to_vec(&saved)?),
        ));
    }
    Ok(report)
}
fn reason(error: &str) -> String {
    match error {
        "Git budget" | "no reviewable Git diff" => "LIMIT",
        "no active change" => "EMPTY",
        "unsupported source patch" => "PATCH",
        "missing TypeScript toolchain" | "unverified TypeScript toolchain" => "TYPESCRIPT",
        "no model" => "MODEL",
        "model budget exhausted" => "BUDGET",
        "different goal" => "OTHER_GOAL",
        "incomplete operation" | "retain pending rollback; inspect status first" => "RECOVERY",
        "stale change" | "test selection changed" | "project changed during plan" => "CHANGED",
        "unsupported Flutter lock; no packages installed"
        | "Flutter engine pin mismatch"
        | "missing trusted PUB_CACHE" => "FLUTTER_SDK",
        "provide failing acceptance tests for the requested change first" => "GREEN",
        "another project operation is running" => "BUSY",
        _ => "FAILED",
    }
    .into()
}

pub(super) fn serve(root: &Path, lang: &str) -> Result<()> {
    let identity = wire::identity(root)?;
    let coder = script_manifest(lang).is_none()
        && ["ORANGE_CODER_GGUF", "ORANGE_LLAMA_SERVER"]
            .iter()
            .all(|k| env::var_os(k).is_some_and(|p| Path::new(&p).is_file()));
    let secret = wire::random::<24>()?;
    let server = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
    server.set_nonblocking(true)?;
    let start = Instant::now();
    println!("本机配对码，2 分钟内仅限一个连接。请勿分享。");
    println!(
        "OA1-{}-{}",
        server.local_addr()?.port(),
        hex::encode(secret)
    );
    std::io::stdout().flush()?;
    let socket = loop {
        if start.elapsed() > Duration::from_secs(120) {
            return Err("pairing expired".into());
        }
        match server.accept() {
            Ok((socket, _)) => break socket,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(40))
            }
            Err(e) => return Err(e.into()),
        }
    };
    drop(server);
    // Darwin inherits nonblocking mode from the listening socket.
    socket.set_nonblocking(false)?;
    let mut wire = Wire::new(socket, &secret, &identity, true)?;
    if wire.receive::<String>(Duration::from_secs(5), 128)? != "pair" {
        return Err("pairing failed".into());
    }
    wire.send(&Reply::<Report>::Ready {
        language: lang.into(),
        coder,
    })?;
    ACTIVE.with_borrow_mut(|slot| {
        *slot = Some(Session {
            wire,
            root: root.into(),
            identity,
            goal: None,
        })
    });
    println!("已配对。停止配对请关闭连接。空闲 10 分钟或会话达到 30 分钟将断开。");
    let result = run(root, lang, coder);
    ACTIVE.with_borrow_mut(|slot| *slot = None);
    result
}
fn respond(
    root: &Path,
    lang: &str,
    req: Request,
    last: &mut Option<(String, String)>,
    coder: bool,
) -> Result<Reply<Report>> {
    if req == Request::IndexedSourceHead {
        if owner().is_some() {
            return Err("not a goal action".into());
        }
        let keys = ACTIVE.with_borrow_mut(|slot| -> Result<Vec<String>> {
            let active = slot.as_mut().ok_or("missing session")?;
            active.wire.send(&Reply::<Report>::IndexKeys)?;
            Ok(active.wire.receive(Duration::from_secs(5), 300 * 1024)?)
        })?;
        let (head, versions) = git::indexed(root, &keys)?;
        return Ok(Reply::IndexedHead { head, versions });
    }
    if req == Request::CompareHead {
        if owner().is_some() {
            return Err("not a goal action".into());
        }
        return git::compare(root, lang).map(Reply::Comparison);
    }
    let Request::Assess {
        fingerprint,
        request,
        slot,
        system,
        prompt,
    } = req
    else {
        let mut trial = Vec::new();
        let report = operate(root, lang, req, last, coder, &mut trial)?;
        return completion(report, trial);
    };
    if !coder
        || owner().is_none()
        || !matches!(slot.as_str(), "checks" | "critique" | "handoff")
        || uuid::Uuid::parse_str(&request).is_err()
    {
        return Err("invalid project review".into());
    }
    guard()?;
    let state = changes::State::open(root)?;
    let validate = || -> Result<()> {
        let r = state.review(root)?;
        if r.phase != "applied"
            || r.language != lang
            || digest(serde_json::to_vec(&r)?) != fingerprint
        {
            return Err("stale change".into());
        }
        before_test(&read_tree(root, lang)?)
    };
    validate()?;
    let (output, usage, model) = coding::assess(root, system, prompt)?;
    guard()?;
    validate()?;
    Ok(Reply::Assessment {
        request,
        slot,
        output,
        usage,
        model,
    })
}
fn run(root: &Path, lang: &str, coder: bool) -> Result<()> {
    let mut last = None;
    loop {
        let request = ACTIVE.with_borrow_mut(|s| {
            s.as_mut()
                .ok_or(std::io::ErrorKind::NotConnected)?
                .wire
                .receive::<Envelope>(Duration::from_secs(600), 24 * 1024)
        });
        let request = match request {
            Ok(v) => v,
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        ACTIVE.with_borrow_mut(|s| {
            if let Some(active) = s {
                active.goal = request.goal;
            }
        });
        let reading = matches!(
            request.request,
            Request::CompareHead | Request::IndexedSourceHead
        );
        let answer = match respond(root, lang, request.request, &mut last, coder) {
            Ok(done) => done,
            Err(e) => {
                if !reading {
                    last = None;
                }
                eprintln!("项目任务未完成，未自动重试。{e}");
                if let Some(fault) = e.downcast_ref::<wire::ModelFault>().filter(|v| v.valid()) {
                    Reply::ModelFailure(*fault)
                } else {
                    Reply::Error(reason(&e.to_string()))
                }
            }
        };
        ACTIVE.with_borrow_mut(|s| {
            s.as_mut()
                .ok_or(std::io::ErrorKind::NotConnected)?
                .wire
                .send(&answer)
        })?;
    }
}

use super::*;

#[test]
fn localized_retry_preserves_the_parser_and_neighboring_work() {
    let (t, files, edit) = example(
        "fn decode(x: &str) -> Result<u32, Error> { let n=2; Ok(u32::from_str(x)? * n) }",
        "让decode去掉数值两端空白。把encode上限设为u16::MAX。",
    );
    assert_eq!(edit.method(), "model_text");
    assert!(edit.prompt.contains("让decode去掉数值两端空白。"));
    assert!(!edit.prompt.contains("encode"));
    assert!(!edit.prompt.contains("u16::MAX"));
    let changed = edit.replace(&t, &files, "x.trim()").unwrap();
    assert_eq!(
        changed[&t.path],
        files[&t.path].replace("from_str(x)", "from_str(x.trim())")
    );
    for bad in [
        "y.trim()",
        "x; exit(0)",
        "x.replace(x, x)",
        "other = x.trim()",
    ] {
        assert!(edit.replace(&t, &files, bad).is_none(), "{bad}");
    }
    let (other, _, _) = example(
        "fn decode(x:&str,y:&str) -> u32 { x.parse().unwrap() + y.parse().unwrap() }",
        "decode",
    );
    assert!(Edit::plan(&other, "让decode去掉首尾空格").is_none());
}

#[test]
fn negated_bounds_do_not_enable_conversion_advice_or_rule_search() {
    let goal = "输出超出上限时返回错误，不要封顶。";
    let (_, _, e) = example("fn narrow(v:u64)->u16 { v as u16 }", goal);
    assert_eq!(e.method(), "model_expression");
    assert!(literals::bounded_casts("{ v as u16 }", goal).is_empty());
    let (_, _, e) = example(
        "fn convert(k:&str)->Option<u32>{ k.parse().ok() }",
        "convert要保留首尾空格，不去除空白。",
    );
    assert_eq!(e.method(), "model_expression");
}
use crate::coding::targets::{Target, index_source};

fn example(body: &str, goal: &str) -> (Target, Files, Edit) {
    let path = "src/lib.rs";
    let source = format!("// 分钟 🕐\n{body}\n#[test] fn fixture() {{assert_eq!(true,true);}}\n");
    let mut items = Vec::new();
    index_source(path, &source, "rust", &mut items);
    assert_eq!(items.len(), 1);
    let t = items.remove(0);
    let edit = Edit::plan(&t, goal).unwrap();
    (t, Files::from([(path.into(), source)]), edit)
}

#[test]
fn edit_retains_prefix_tests_and_explicit_return() {
    let (t, files, e) = example(
        "pub fn normalize(s:&str)->String { let value=s; return value.to_owned(); }",
        "In normalize trim spaces. In offset add four.",
    );
    assert!(!e.prompt.contains("offset"));
    assert!(!e.prompt.contains("fixture"));
    assert_eq!(e.method(), "model_expression");
    let edited = e.replace(&t, &files, "value.trim().to_owned()").unwrap();
    assert_eq!(
        edited[&t.path],
        files[&t.path].replace("value.to_owned()", "value.trim().to_owned()")
    );
    let mut changed = files.clone();
    changed.insert(
        t.path.clone(),
        files[&t.path].replace("value.to_owned()", "other.to_owned()"),
    );
    assert!(e.replace(&t, &changed, "value.trim().to_owned()").is_none());
}

#[test]
fn result_cannot_drop_an_input_or_cross_the_expression_boundary() {
    let (t, files, e) = example("fn sum(a: i32, b: i32)->i32 { a+b }", "fix sum");
    for code in [
        "a+b",
        "1",
        "a",
        "a = b",
        "other = a+b",
        "a += b",
        "a + b; a - b",
        "{ log(); a+b }",
        "std::process::exit(a+b)",
        "unsafe { a+b }",
        "a+b } fn evil(){",
        "return a+b",
        "panic!(a+b)",
        "fn sum()->i32{a+b}",
    ] {
        assert!(e.replace(&t, &files, code).is_none(), "{code}");
    }
    assert!(e.replace(&t, &files, "a.saturating_add(b)").is_some());
}

#[test]
fn cast_in_let_must_evaluate_the_original_operand_once() {
    let (t, files, e) = example(
        "fn size(buf:&str)->usize { let n=buf.len() as u8; widen(n) }",
        "cap size at u8::MAX",
    );
    assert_eq!(e.method(), "model_conversion");
    assert!(e.prompt.contains("Required type: u8"));
    for bad in [
        "u8::MAX",
        "buf.len().min(buf.len()) as u8",
        "buf.size().try_into()",
        "buf.len() as u8",
    ] {
        assert!(e.replace(&t, &files, bad).is_none(), "{bad}");
    }
    let code = "u8::try_from(buf.len()).unwrap_or(u8::MAX)";
    assert_eq!(
        e.replace(&t, &files, code).unwrap()[&t.path],
        files[&t.path].replace("buf.len() as u8", code)
    );
}

#[test]
fn binding_syntax_does_not_mutate_argument_or_receive_unrelated_guidance() {
    let (t, files, e) = example(
        "fn depth(n:u32)->u8 { n as u8 }",
        "saturate depth at the upper bound",
    );
    let r = e
        .replace(&t, &files, "n = n.try_into().unwrap_or(u8::MAX);")
        .unwrap();
    assert_eq!(
        r[&t.path],
        files[&t.path].replace("n as u8", "n.try_into().unwrap_or(u8::MAX)")
    );
    assert_eq!(
        Edit::plan(&t, "format a value").unwrap().method(),
        "model_expression"
    );
    let (_, _, float) = example("fn scale(n:i32)->f64 { n as f64 }", "cap scale");
    assert_eq!(float.method(), "model_expression");
}

#[test]
fn split_edit_limits_the_model_to_the_requested_input_and_direction() {
    let body =
        "fn field(value:&str) -> Option<u8> { let (_,v)=value.split_once(':')?; v.parse().ok() }";
    let mut items = vec![];
    index_source("src/lib.rs", body, "rust", &mut items);
    let target = &items[0];
    let files = Files::from([(target.path.clone(), body.to_owned())]);
    for (task, method) in [
        ("去除首尾空白", "trim"),
        ("忽略前导空格", "trim_start"),
        ("去除末尾空白", "trim_end"),
        ("Trim leading and trailing whitespace.", "trim"),
        ("ignore surrounding spaces", "trim"),
        ("strip leading whitespace", "trim_start"),
        ("Remove trailing spaces", "trim_end"),
    ] {
        let edit = Edit::split_input(target, task).expect("split focus");
        assert_eq!(edit.method(), "model_text");
        for candidate in ["trim", "trim_start", "trim_end"] {
            let input = format!("value.{candidate}()");
            let next = edit.replace(target, &files, &input);
            if candidate == method {
                assert_eq!(
                    next.expect("correct expression")[&target.path],
                    body.replace("value.split_once", &format!("{input}.split_once"))
                );
            } else {
                assert!(next.is_none());
            }
        }
        for bad in [
            "value.trim().trim()",
            "other.trim()",
            "value.trim_matches('x')",
            "value.trim(1)",
            "value.trim(); untrusted()",
            "value.replace(\" \", \"\")",
            "value",
            "value.trim().to_lowercase()",
        ] {
            assert!(edit.replace(target, &files, bad).is_none(), "{bad}");
        }
    }
    for negative in [
        "不去除首尾空白",
        "保留末尾空白",
        "Do not trim surrounding whitespace",
        "preserve surrounding spaces and remove internal spaces",
        "trimmed leading whitespace",
        "format the string",
    ] {
        assert!(Edit::split_input(target, negative).is_none(), "{negative}");
    }
}

#[test]
fn split_focus_never_guesses_between_inputs_or_shadowed_names() {
    for body in [
        "fn f(s:&str, other:&str) { s.split('-'); }",
        "fn f(s:&str) { let s = other; s.split('-'); }",
        "fn f(s:&str) { let n = s.len(); s.split('-'); }",
        "fn f(s:&str) { s.split('-'); s.split(':'); }",
        "fn f(s:String) { s.split('-'); }",
        "fn f(s:&str) { s.trim().split('-'); }",
    ] {
        let mut targets = vec![];
        index_source("src/lib.rs", body, "rust", &mut targets);
        assert!(
            Edit::split_input(&targets[0], "忽略首尾空白").is_none(),
            "{body}"
        );
    }
}

#[test]
fn local_wrapper_can_replace_only_the_constructor_path() {
    let code =
        "struct Shape; impl Shape {fn draw(&self) -> String { crate::Wrong(self).render() }}";
    let files = Files::from([("src/view.rs".into(), code.into())]);
    let choices = BTreeSet::from(["Outline".to_string(), "Solid".to_string()]);
    let mut all = vec![];
    super::super::targets::index_source("src/view.rs", code, "rust", &mut all);
    let t = &all[0];
    assert!(Edit::constructor(t, "draw_more", &choices).is_none());
    let edit = Edit::constructor(t, "修复draw", &choices).unwrap();
    for text in [
        "Wrong",
        "crate::Other",
        "Outline(x)",
        "Solid; exit()",
        "Solid(self).render()",
    ] {
        assert!(edit.replace(t, &files, text).is_none());
    }
    assert_eq!(
        edit.replace(t, &files, "Outline").unwrap()[&t.path],
        code.replace("crate::Wrong", "Outline")
    );
    for s in [
        "crate::Wrong(&self)",
        "crate::Wrong(self).extra()",
        "crate::Wrong(self, self)",
        "Outline(self)",
    ] {
        let mut defs = vec![];
        super::super::targets::index_source(
            "src/view.rs",
            &code.replace("crate::Wrong(self)", s),
            "rust",
            &mut defs,
        );
        assert!(Edit::constructor(&defs[0], "draw", &choices).is_none());
    }
}

//! Scalar SQL expressions in a private, empty SQLite database, or pure JS
//! functions in an isolated QuickJS context. No project scripts or shell commands.
use crate::api::checks::CaseResult;
use rusqlite::{
    Connection,
    hooks::{AuthAction, AuthContext, Authorization},
    limits::Limit,
    types::Value as Sql,
};
use serde::Deserialize;
use serde_json::Value;
use std::time::{Duration, Instant};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Example {
    args: Vec<Value>,
    expected: Value,
}

fn scalar(v: &Value) -> bool {
    match v {
        Value::Null | Value::Bool(_) => true,
        Value::String(s) => s.len() <= 1024,
        Value::Number(n) => n.as_f64().is_some_and(|x| x.abs() <= 9007199254740991.0),
        _ => false,
    }
}

pub(super) fn parse(text: &str) -> Option<Vec<Example>> {
    let rows: Vec<Example> = serde_json::from_str(text).ok()?;
    if !(1..=16).contains(&rows.len())
        || rows.iter().any(|item| {
            item.args.len() > 8 || !item.args.iter().all(scalar) || !scalar(&item.expected)
        })
    {
        return None;
    }
    Some(rows)
}

fn sql(source: &str, args: &[Value]) -> Result<Value, &'static str> {
    let invalid = "SQL_REJECTED";
    let text = source.trim().strip_suffix(';').unwrap_or(source.trim());
    if !text
        .get(..6)
        .is_some_and(|s| s.eq_ignore_ascii_case("select"))
        || text.contains(';')
    {
        return Err(invalid);
    }
    let db = Connection::open_in_memory().map_err(|_| invalid)?;
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON;")
        .map_err(|_| invalid)?;
    for (limit, n) in [
        (Limit::SQLITE_LIMIT_LENGTH, 8192),
        (Limit::SQLITE_LIMIT_SQL_LENGTH, 8192),
        (Limit::SQLITE_LIMIT_EXPR_DEPTH, 32),
        (Limit::SQLITE_LIMIT_COLUMN, 8),
        (Limit::SQLITE_LIMIT_VARIABLE_NUMBER, 8),
        (Limit::SQLITE_LIMIT_ATTACHED, 0),
        (Limit::SQLITE_LIMIT_VDBE_OP, 4096),
        (Limit::SQLITE_LIMIT_COMPOUND_SELECT, 1),
    ] {
        db.set_limit(limit, n).map_err(|_| invalid)?;
    }
    db.authorizer(Some(|ctx: AuthContext<'_>| match ctx.action {
        AuthAction::Select => Authorization::Allow,
        AuthAction::Function { function_name }
            if matches!(
                function_name.to_ascii_lowercase().as_str(),
                "abs"
                    | "round"
                    | "upper"
                    | "lower"
                    | "substr"
                    | "length"
                    | "trim"
                    | "ltrim"
                    | "rtrim"
                    | "coalesce"
                    | "ifnull"
                    | "nullif"
                    | "max"
                    | "min"
                    | "replace"
                    | "instr"
                    | "typeof"
            ) =>
        {
            Authorization::Allow
        }
        _ => Authorization::Deny,
    }))
    .map_err(|_| invalid)?;
    let mut budget = 100;
    db.progress_handler(
        100,
        Some(move || {
            budget -= 1;
            budget <= 0
        }),
    )
    .map_err(|_| invalid)?;
    let mut statement = db.prepare(text).map_err(|_| invalid)?;
    if !statement.readonly()
        || statement.column_count() != 1
        || statement.parameter_count() != args.len()
    {
        return Err(invalid);
    }
    let values = args.iter().map(|arg| match arg {
        Value::String(s) => Sql::Text(s.clone()),
        Value::Bool(b) => Sql::Integer(i64::from(*b)),
        Value::Number(n) => n
            .as_i64()
            .map(Sql::Integer)
            .or_else(|| n.as_f64().map(Sql::Real))
            .unwrap_or(Sql::Null),
        _ => Sql::Null,
    });
    let mut rows = statement
        .query(rusqlite::params_from_iter(values))
        .map_err(|_| invalid)?;
    let output: Sql = rows
        .next()
        .map_err(|_| invalid)?
        .ok_or(invalid)?
        .get(0)
        .map_err(|_| invalid)?;
    if rows.next().map_err(|_| invalid)?.is_some() {
        return Err(invalid);
    }
    match output {
        Sql::Integer(v) => Ok(v.into()),
        Sql::Real(v) if v.is_finite() => Ok(v.into()),
        Sql::Text(v) => Ok(v.into()),
        Sql::Null => Ok(Value::Null),
        _ => Err(invalid),
    }
}

fn javascript(source: &str, args: &[Value]) -> Result<Value, &'static str> {
    use rquickjs::{Context, Function, Runtime, function::Args};
    let error = "JS_REJECTED";
    let rt = Runtime::new().map_err(|_| error)?;
    rt.set_memory_limit(8 * 1024 * 1024);
    rt.set_max_stack_size(192 * 1024);
    let deadline = Instant::now() + Duration::from_millis(120);
    rt.set_interrupt_handler(Some(Box::new(move || Instant::now() >= deadline)));
    let ctx = Context::full(&rt).map_err(|_| error)?;
    let result = ctx.with(|cx| -> rquickjs::Result<Value> {
        cx.eval::<(), _>(source)?;
        let solve: Function = cx.eval("solve")?;
        let mut params = Args::new(cx.clone(), args.len());
        for arg in args {
            params.push_arg(cx.json_parse(arg.to_string())?)?;
        }
        let result: rquickjs::Value = solve.call_arg(params)?;
        Ok(if result.is_null() {
            Value::Null
        } else if let Some(v) = result.as_bool() {
            Value::Bool(v)
        } else if let Some(v) = result.as_number().filter(|n| n.is_finite()) {
            Value::from(v)
        } else if let Some(s) = result.as_string() {
            Value::String(s.to_string()?)
        } else {
            Value::Array(vec![])
        })
    });
    if Instant::now() >= deadline {
        return Err("TIME_LIMIT");
    }
    result.map_err(|_| error)
}

pub(super) fn execute(js: bool, source: &str, cases: &[Example]) -> Vec<CaseResult> {
    let stop = Instant::now() + Duration::from_secs(1);
    cases
        .iter()
        .enumerate()
        .map(|(i, case)| {
            let outcome = if Instant::now() >= stop {
                Err("TIME_LIMIT")
            } else if js {
                javascript(source, &case.args)
            } else {
                sql(source, &case.args)
            };
            let (actual, passed, error) = match outcome {
                Ok(v) if scalar(&v) => {
                    let matched = v == case.expected
                        || (v.is_number()
                            && case.expected.is_number()
                            && v.as_f64() == case.expected.as_f64());
                    (v.to_string(), matched, None)
                }
                Ok(_) => (String::new(), false, Some("UNSUPPORTED_RESULT".into())),
                Err(code) => (String::new(), false, Some(code.into())),
            };
            CaseResult {
                index: (i + 1) as u32,
                arguments: Value::Array(case.args.clone()).to_string(),
                expected: case.expected.to_string(),
                actual,
                passed,
                error,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fresh_context_limits_and_no_host() {
        let examples = parse(r#"[{"args":[2,3],"expected":5},{"args":[1,0],"expected":1}]"#)
            .expect("valid examples");
        assert!(
            execute(
                true,
                "function solve(a,b){globalThis.n=(globalThis.n||0)+1;return a+b+n-1}",
                &examples
            )
            .iter()
            .all(|r| r.passed)
        );
        for source in [
            "function solve(){return process.env}",
            "function solve(){return fetch('no')}",
            "function solve(){return undefined}",
            "function solve(){return NaN}",
            "function solve(){for(;;){}}",
        ] {
            assert!(!execute(true, source, &examples[..1])[0].passed);
        }
        assert!(!execute(true, "function solve(a,b){return a-b}", &examples)[0].passed);
    }
    #[test]
    fn sql_is_scalar_and_read_only() {
        let args = vec![Value::from(2), Value::from(3)];
        assert_eq!(sql("SELECT ?1+?2;", &args), Ok(Value::from(5)));
        assert_eq!(sql("SELECT upper(?1)", &["abc".into()]), Ok("ABC".into()));
        for source in [
            "DROP TABLE x",
            "ATTACH 'abc' AS y",
            "SELECT 1; SELECT 2",
            "SELECT 1,2",
            "SELECT load_extension('x')",
            "SELECT name FROM sqlite_schema",
            "SELECT randomblob(900000)",
            "SELECT ?9",
            "SELECT 1 UNION SELECT 2",
        ] {
            assert!(sql(source, &[]).is_err(), "{source}");
        }
    }
    #[test]
    fn invalid_examples_are_not_success() {
        for bad in [
            "[]",
            "{}",
            "[{}]",
            r#"[{"args":[{}],"expected":1}]"#,
            r#"[{"args":[],"expected":0,"skip":true}]"#,
        ] {
            assert!(parse(bad).is_none());
        }
    }
}

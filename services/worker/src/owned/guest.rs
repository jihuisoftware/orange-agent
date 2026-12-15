//! The only supported guest ABI is memory in, memory out. No WASI, imports,
//! environment, host descriptors, persistent memory or dynamically linked code.
use super::workspace_wire::{FUEL, MAX_FILE, MAX_INPUTS, MAX_OUTPUT, MAX_TOTAL, MEMORY};
use std::io::{Read, Write};
use wasmi::{Config, EnforcedLimits, Engine, Linker, Module, Store, StoreLimitsBuilder};
const MAX_FRAME: usize = MAX_TOTAL as usize + 4 + MAX_INPUTS * (8 + 160);

fn interpret(binary: &[u8], input: &[u8]) -> Option<String> {
    if binary.len() > MAX_FILE as usize || input.len() > MAX_FRAME {
        return None;
    }
    let mut config = Config::default();
    config
        .consume_fuel(true)
        .enforced_limits(EnforcedLimits::strict())
        .set_max_recursion_depth(128)
        .set_max_stack_height(256 * 1024)
        .wasm_multi_memory(false)
        .wasm_reference_types(false)
        .wasm_tail_call(false);
    let engine = Engine::new(&config);
    let module = Module::new(&engine, binary).ok()?;
    if module.imports().next().is_some() {
        return None;
    }
    let limits = StoreLimitsBuilder::new()
        .instances(1)
        .memories(1)
        .tables(1)
        .memory_size(MEMORY)
        .table_elements(256)
        .trap_on_grow_failure(true)
        .build();
    let mut store = Store::new(&engine, limits);
    store.limiter(|s| s);
    store.set_fuel(FUEL).ok()?;
    let instance = Linker::new(&engine)
        .instantiate_and_start(&mut store, &module)
        .ok()?;
    let mem = instance.get_memory(&store, "memory")?;
    let run = instance
        .get_typed_func::<(i32, i32, i32, i32), i32>(&store, "orange_run")
        .ok()?;
    let offset = mem.data_size(&store);
    let destination = offset + input.len();
    let extra = (input.len() + MAX_OUTPUT).div_ceil(65536);
    mem.grow(&mut store, extra as u64).ok()?;
    mem.write(&mut store, offset, input).ok()?;
    let size = run
        .call(
            &mut store,
            (
                offset as i32,
                input.len() as i32,
                destination as i32,
                MAX_OUTPUT as i32,
            ),
        )
        .ok()?;
    let count = usize::try_from(size)
        .ok()
        .filter(|n| (1..=MAX_OUTPUT).contains(n))?;
    let mut data = vec![0; count];
    mem.read(&store, destination, &mut data).ok()?;
    let output = String::from_utf8(data).ok()?;
    (!output.trim().is_empty() && !output.contains('\0')).then_some(output)
}

pub fn execute_guest() -> std::io::Result<()> {
    use std::io::{Error, ErrorKind};
    #[cfg(target_os = "linux")]
    {
        use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
        for (key, cap) in [
            (Resource::Cpu, 3),
            (Resource::As, 256 * 1024 * 1024),
            (Resource::Core, 0),
            (Resource::Fsize, 0),
        ] {
            let n = Some(getrlimit(key).maximum.map_or(cap, |n| n.min(cap)));
            setrlimit(
                key,
                Rlimit {
                    current: n,
                    maximum: n,
                },
            )?;
        }
    }
    let bad = || Error::from(ErrorKind::InvalidData);
    let mut input = std::io::stdin().lock();
    let mut count = [0; 4];
    input.read_exact(&mut count)?;
    let n = u32::from_le_bytes(count);
    if n > MAX_FILE {
        return Err(bad());
    }
    let mut code = vec![0; n as usize];
    input.read_exact(&mut code)?;
    let mut frame = Vec::new();
    input.take((MAX_FRAME + 1) as u64).read_to_end(&mut frame)?;
    let text = interpret(&code, &frame).ok_or_else(bad)?;
    std::io::stdout().write_all(text.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    // A function with four i32 arguments and one i32 return. A fresh memory
    // stores a single literal byte at the output pointer.
    fn program(body: &[u8]) -> Vec<u8> {
        let mut bin=hex::decode("0061736d0100000001090160047f7f7f7f017f030201000503010001071702066d656d6f727902000a6f72616e67655f72756e0000").expect("wasm");
        bin.extend([10, body.len() as u8 + 4, 1, body.len() as u8 + 2, 0]);
        bin.extend(body);
        bin.push(11);
        bin
    }
    #[test]
    fn isolated_output_and_traps() {
        let mut body = vec![32, 2, 65, 193, 0, 58, 0, 0, 65, 1];
        assert_eq!(interpret(&program(&body), b"hello").as_deref(), Some("A"));
        body[3] = 194;
        assert_eq!(interpret(&program(&body), b"hello").as_deref(), Some("B"));
        assert!(interpret(&program(&[0]), b"").is_none());
        assert!(interpret(&program(&[3, 64, 12, 0, 11, 65, 0]), b"").is_none());
        assert!(interpret(&program(&[65, 127]), b"").is_none());
    }
}

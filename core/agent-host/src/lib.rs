//! Personal host policy and execution. No Flutter, platform handles or network
//! credentials cross this boundary. The platform supplies authorized executors.
#![forbid(unsafe_code)]
pub mod digest;
#[cfg(unix)]
pub mod ipc;
pub mod journal;
pub mod scheduler;

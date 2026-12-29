mod actor;
pub mod api;
mod host;
#[cfg(unix)]
pub use host::collaboration::delegation::DaemonMission;
#[cfg(unix)]
pub use host::studio::queue::DaemonTurn;
#[cfg(unix)]
pub use host::studio::queue::digest::{DaemonDigest, DigestOffer, DueDigest};
mod service;
// Reviewed upstream FFI/codec assertions live only in generated glue. Handwritten
// Host code keeps deny(unsafe_code) and Clippy's unwrap check. Generation hashes
// and real native tests guard this boundary; no business logic belongs here.
#[allow(unsafe_code, clippy::unwrap_used)]
mod frb_generated;

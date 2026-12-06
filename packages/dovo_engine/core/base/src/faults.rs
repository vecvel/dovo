//! Faults: a trap (a panic) in the core ends the job it happened in, is counted, and never unwinds
//! further. The C interface runs every call under `guarded` (and installs the hook that records
//! each fault's description, see the ffi crate); work the core runs on its own threads, such as a
//! reader's background scan, uses it directly.

use std::any::Any;
use std::cell::RefCell;
use std::panic::{AssertUnwindSafe, PanicHookInfo, catch_unwind};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

static FAULTS: AtomicU64 = AtomicU64::new(0);
static LAST_FAULT: Mutex<String> = Mutex::new(String::new());

thread_local! {
    /// The description of the fault this thread is unwinding from, taken by the guard that
    /// catches it.
    static THIS_FAULT: RefCell<String> = const { RefCell::new(String::new()) };
}

fn payload_text(payload: &(dyn Any + Send)) -> String {
    payload
        .downcast_ref::<&str>()
        .map(|s| s.to_string())
        .or_else(|| payload.downcast_ref::<String>().cloned())
        .unwrap_or_default()
}

/// Records a fault as it starts unwinding: the body of the panic hook the C interface installs
/// (faults are recorded, never printed).
pub fn record(info: &PanicHookInfo<'_>) {
    let at = info.location().map(|l| format!(" at {}:{}", l.file(), l.line())).unwrap_or_default();
    let text = format!("{}{at}", payload_text(info.payload()));
    let _ = THIS_FAULT.try_with(|t| t.replace(text.clone()));
    if let Ok(mut last) = LAST_FAULT.lock() {
        *last = text;
    }
}

/// Runs `f` under the fault guard: its value, or the description of the fault that ended it
/// (never empty). Each call answers for its own work only, whatever other threads meet meanwhile.
pub fn guarded<T>(f: impl FnOnce() -> T) -> Result<T, String> {
    let _ = THIS_FAULT.try_with(|t| t.borrow_mut().clear());
    catch_unwind(AssertUnwindSafe(f)).map_err(|payload| {
        FAULTS.fetch_add(1, Ordering::Relaxed);
        let mut text = THIS_FAULT.try_with(|t| t.take()).unwrap_or_default();
        if text.is_empty() {
            text = payload_text(&*payload);
        }
        if text.is_empty() {
            text = "fault".to_string();
        }
        text
    })
}

/// The number of faults so far.
pub fn count() -> u64 {
    FAULTS.load(Ordering::Relaxed)
}

/// The description of the latest fault recorded (empty when none was).
pub fn last() -> String {
    LAST_FAULT.lock().map(|s| s.clone()).unwrap_or_default()
}

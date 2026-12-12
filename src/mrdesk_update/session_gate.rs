//! Read-only session preflight. A snapshot is NOT an installation permit:
//! the existing upstream counter is last-writer-wins and sessions may begin
//! after a check. A cross-process admission/reservation protocol is required
//! before any MSI launch is implemented.
use super::*;
use crate::ipc::{self, Data};
use hbb_common::tokio;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Observation {
    Active,
    Unknown,
    IdleObserved,
}

impl Observation {
    fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Unknown => "unknown",
            Self::IdleObserved => "idle_observed",
        }
    }
}

fn combine(local_before: bool, remote_idle: Option<bool>, local_after: bool) -> Observation {
    if local_before || local_after || remote_idle == Some(false) {
        Observation::Active
    } else if remote_idle == Some(true) {
        Observation::IdleObserved
    } else {
        Observation::Unknown
    }
}

// The local Flutter map covers every peer/type registered in this process,
// including multiple windows and sessions that have not yet authenticated.
// The upstream check includes incoming ALIVE_CONNS and its controlling count.
// Neither alone proves global idleness.
pub(crate) fn local_busy() -> bool {
    !crate::updater::has_no_active_conns()
        || !crate::flutter::sessions::get_sessions().is_empty()
}

// Only called for a request on the authenticated Windows main IPC listener.
// Return no identity, remote ID, address, or credentials.
pub(crate) fn server_snapshot() -> Option<(bool, bool)> {
    if !installed_technician() {
        return None;
    }
    Some((!local_busy(), super::session_lock::enabled()))
}

async fn remote_snapshot() -> ResultType<(Option<bool>, Option<u32>)> {
    const MS: u64 = 1000;
    let mut connection = ipc::connect(MS, "").await?;
    let pid = connection.mrdesk_server_pid()?;
    connection.send(&Data::MrDeskSessionSnapshot(None)).await?;
    match connection.next_timeout(MS).await? {
        Some(Data::MrDeskSessionSnapshot(Some((idle, enabled)))) =>
            Ok((Some(idle), if enabled { Some(pid) } else { None })),
        Some(Data::MrDeskSessionSnapshot(None)) => Ok((None, None)),
        _ => Err(anyhow!("unexpected session snapshot response")),
    }
}

fn observe() -> (Observation, Option<u32>) {
    let before = local_busy();
    if before {
        return (Observation::Active, None);
    }
    let (remote, peer_pid) = tokio::runtime::Builder::new_current_thread()
        .enable_all().build().ok().and_then(|runtime| {
            runtime.block_on(async {
                tokio::time::timeout(Duration::from_secs(3), remote_snapshot())
                    .await.ok().and_then(Result::ok)
            })
        }).unwrap_or((None, None));
    (combine(before, remote, local_busy()), peer_pid)
}

// Optional background work only. No exclusive Gate probe and no session
// admission changes. A sample is not a continuous guarantee; a scheduler
// must recheck it, cancel network work on activity, and treat errors as busy.
pub(super) fn background_idle() -> bool {
    if !installed_technician() || !super::session_lock::enabled() || local_busy() {
        return false;
    }
    let (observation, peer_pid) = observe();
    observation == Observation::IdleObserved
        && peer_pid.is_some_and(|pid| super::process_inventory::all_activity_idle(pid).unwrap_or(false))
        && !local_busy()
}

pub(crate) fn snapshot() -> String {
    if !installed_technician() {
        return json!({"status":"unsupported","install_allowed":false}).to_string();
    }
    // No snapshot can grant installation permission, even when idle.
    let (observation, peer_pid) = observe();
    let inventory = super::process_inventory::inspect(peer_pid);
    let gate = if observation == Observation::IdleObserved &&
        inventory.status() == "observed_participants" {
        super::session_lock::probe()
    } else { "not_probed" };
    json!({"status":observation.as_str(),"gate":gate,
        "inventory":inventory.report(),"install_allowed":false}).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn active_on_any_positive_busy_evidence() {
        for remote in [None, Some(true), Some(false)] {
            assert_eq!(combine(true, remote, false), Observation::Active);
            assert_eq!(combine(false, remote, true), Observation::Active);
        }
        assert_eq!(combine(false, Some(false), false), Observation::Active);
    }

    #[test]
    fn missing_ipc_never_means_idle() {
        assert_eq!(combine(false, None, false), Observation::Unknown);
    }

    #[test]
    fn only_confirmed_observation_is_idle_not_permission() {
        assert_eq!(combine(false, Some(true), false), Observation::IdleObserved);
        assert_eq!(Observation::IdleObserved.as_str(), "idle_observed");
    }
}

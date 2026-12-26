// SPDX-License-Identifier: GPL-3.0-only
//! A temporary authorization tunnel has no player or launch payload. The app
//! starts a new, pinned WAN connection only after this blocking call returns.
use super::*;

#[cfg(feature = "apple-wan")]
pub(super) fn save(
    pair: &wan::PairOpen,
    pending: &PendingLaunch,
    record: &Record,
    notify: &dyn Fn(i32, &[u8]) -> bool,
) -> Result<(), Failure> {
    // Never check cancellation between the host's commit and the Keychain
    // callback. A newly saved grant must not depend on the first stream.
    let bytes = serde_json::to_vec(&serde_json::json!({
        "id": pair.id, "name": pair.name, "port": pair.bridge.remote_base, "record": record,
    }))
    .map_err(|_| Failure::Identity)?;
    if bytes.len() > 18_432 || !notify(2, &bytes) {
        return Err(Failure::Setup("pairing storage".into()));
    }
    if !c_api::session_commit_pairing(pending.request, pending.attempt, &pair.id, Some(&pair.name))
    {
        return Err(Failure::Cancelled);
    }
    Ok(())
}

#[cfg(feature = "apple-wan")]
pub(super) fn authorize(
    pending: &PendingLaunch,
    client: &ClientIdentity,
    device: &str,
    pair: wan::PairOpen,
    notify: &dyn Fn(i32, &[u8]) -> bool,
) -> Result<(), Failure> {
    pending.check()?;
    if !c_api::session_authorizing(pending.request, pending.attempt) {
        return Err(Failure::Cancelled);
    }
    // Keep this bridge on the worker stack, outside pending.bridge. Cancel
    // interrupts ordinary requests, but must not tear down the commit response.
    let mut platform = Authorization {
        id: &pair.id,
        device,
        temporary: Some(&pair),
        client,
        pending,
        gs: GameStreamClient::new(
            client,
            "127.0.0.1",
            pair.bridge.local_base,
            Some(pair.certificate.clone()),
        )
        .with_request(&pending.worker),
        notify,
        token: String::new(),
        pin: String::new(),
        saved: None,
    };
    match pairing::pair(
        &pending.worker,
        &pair.id,
        pairing::Channel::TemporaryBridge {
            certificate: &pair.certificate,
            saved_uuid: None,
        },
        &mut platform,
    )? {
        pairing::Next::OpenPairedBridge => Ok(()),
        pairing::Next::VerifyLan => Err(Failure::Protocol("temporary pairing route".into())),
    }
}

#[cfg(feature = "apple-wan")]
fn run(
    request: i64,
    attempt: i64,
    input: &[u8],
    identity: &[u8],
    notify: &dyn Fn(i32, &[u8]) -> bool,
) -> Result<(), i32> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Input {
        device_name: String,
        #[serde(default)]
        network: wan::Settings,
    }
    if input.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
        return Err(INVALID);
    }
    let input: Input = serde_json::from_slice(input).map_err(|_| INVALID)?;
    if input.device_name.trim().is_empty() || input.device_name.len() > 128 {
        return Err(INVALID);
    }
    let pending = reserve(request, attempt, "pair.invalid")?;
    input.network.validate()?;
    pending.check().map_err(status)?;
    let code = c_api::session_take_pair_code(request, attempt).ok_or(PAIR_CODE)?;
    let client = ClientIdentity::from_saved(identity).map_err(|_| IDENTITY)?;
    let result = wan::open_pair(
        &client,
        code,
        &pending.worker,
        &|id| pending.check().is_ok() && notify(3, id.as_bytes()),
        &input.network,
    );
    pending.check().map_err(status)?;
    let pair = result.map_err(|failure| match failure {
        Failure::Busy => ALREADY_PAIRED,
        other => status(other),
    })?;
    authorize(&pending, &client, &input.device_name, pair, notify).map_err(status)?;
    pending.check().map_err(status)
}

/// # Safety
/// Both input buffers must remain readable and the callback/context valid
/// throughout this call. Do not retain borrowed bytes or unwind from notify.
#[no_mangle]
pub unsafe extern "C" fn fl_client_wan_pair(
    request: i64,
    attempt: i64,
    input: *const u8,
    input_len: usize,
    identity: *const u8,
    identity_len: usize,
    context: *mut c_void,
    notify: Option<Notify>,
) -> i32 {
    let Some(notify) = notify else { return INVALID };
    if input.is_null()
        || !(1..=MAX_INPUT).contains(&input_len)
        || identity.is_null()
        || !(1..=16384).contains(&identity_len)
    {
        return INVALID;
    }
    #[cfg(feature = "apple-wan")]
    {
        let input = unsafe { std::slice::from_raw_parts(input, input_len) };
        let identity = unsafe { std::slice::from_raw_parts(identity, identity_len) };
        match run(request, attempt, input, identity, &|kind, bytes| unsafe {
            notify(context, kind, bytes.as_ptr(), bytes.len()) == 1
        }) {
            Ok(()) => 1,
            Err(error) => error,
        }
    }
    #[cfg(not(feature = "apple-wan"))]
    {
        let _ = (request, attempt, context, notify);
        WAN_SETUP
    }
}

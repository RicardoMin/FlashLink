//! Windows pairing I/O. A temporary WAN tunnel is dropped before connecting
//! with the saved identity. No offer code is retained here.
use super::*;
use pairing::{Channel, Consent, Next, Platform};
use session::Status;

struct Authorization<'a> {
    ctx: &'a SessionContext,
    identity: &'a ClientIdentity,
    id: &'a str,
    name: &'a str,
    address: &'a str,
    port: u16,
    tunnel: Option<&'a PairTunnel>,
    gs: GameStreamClient<'a>,
    token: String,
    pin: String,
}

impl SessionContext {
    pub(super) fn authorize_host(
        &self,
        identity: &ClientIdentity,
        id: &str,
        name: &str,
        address: &str,
        port: u16,
        temporary: Option<(PairTunnel, Vec<u8>)>,
    ) {
        if self.cancelled() {
            return;
        }
        self.update_session(|s| {
            s.host_id = Some(id.into());
            s.host_name = Some(name.into());
            if let Some((tunnel, _)) = &temporary {
                paired::report(s, tunnel.link);
            } else {
                s.route = Some(LAN_ROUTE.into());
            }
            s.stage = "正在校验设备身份…".into();
        });
        let saved = if temporary.is_some() {
            match PairedHostStore::new(&self.client_dir).find(id) {
                Ok(saved) => saved,
                Err(e) => {
                    return self.session_failed(Failure::Setup(format!("无法读取配对记录：{e}")))
                }
            }
        } else {
            None
        };
        if let Some(host) = &saved {
            if let Err(error) = host.verified_certificate() {
                return self.session_failed(error);
            }
        }
        let (channel, tunnel, cert) = match &temporary {
            Some((tunnel, cert)) => (
                Channel::TemporaryBridge {
                    certificate: cert,
                    saved_uuid: saved.as_ref().map(|host| host.uuid.as_str()),
                },
                Some(tunnel),
                Some(cert.clone()),
            ),
            None => (Channel::Lan, None, None),
        };
        let mut platform = Authorization {
            ctx: self,
            identity,
            id,
            name,
            address,
            port,
            tunnel,
            gs: GameStreamClient::new(identity, address, port, cert).with_request(&self.request),
            token: String::new(),
            pin: String::new(),
        };
        let next = match pairing::pair(&self.request, id, channel, &mut platform) {
            Ok(next) => next,
            Err(Failure::Protocol(reason) | Failure::Transport(reason)) => {
                self.fail(
                    None,
                    None,
                    FailureCategory::PairingFailed,
                    format!("配对未完成：{reason}"),
                    tunnel.map(PairTunnel::diagnostic_summary),
                );
                return;
            }
            Err(error) => return self.session_failed(error),
        };
        // Also applies when a device restores a saved grant without a new PIN.
        // The temporary transcript must never reach the player.
        drop(temporary);
        self.update_session(|s| {
            s.phase = ClientSessionPhase::Connecting;
            s.pairing_code = None;
            s.stage = "配对成功，正在准备远程桌面…".into();
        });
        // Run the normal pinned mTLS + UUID + PairStatus checks before any
        // launch, including the very first desktop after LAN authorization.
        let selected = (next == Next::VerifyLan).then_some((address, port));
        if self.connect_saved_host(id, Some(next), selected) {
            self.session_failed(Failure::MissingPairing);
        }
    }
}

impl Authorization<'_> {
    fn record(&self, info: &gamestream::ServerInfo, cert: &[u8]) -> PairedHost {
        PairedHost {
            id: self.id.into(),
            name: self.name.into(),
            uuid: info.unique_id.clone(),
            address: if self.tunnel.is_some() {
                lan_address(info.local_ip.as_deref())
            } else {
                self.address.into()
            },
            port: self.tunnel.map_or(self.port, |b| b.remote_base),
            remote_address: info.external_ip.clone(),
            cert_pem: String::from_utf8(encode_cert_pem(cert)).expect("PEM is ASCII"),
            device: None,
            last_route: None,
            last_path: None,
            last_transport: None,
            last_connected_unix: 0,
        }
    }
}

impl Platform for Authorization<'_> {
    type Record = PairedHost;

    fn probe(
        &mut self,
        certificate: &[u8],
        timeout: Duration,
    ) -> Result<Status<PairedHost>, Failure> {
        let info = self.gs.server_info_https(timeout)?;
        let record = self.record(&info, certificate);
        Ok(Status {
            uuid: info.unique_id,
            paired: info.paired,
            handle: record,
        })
    }

    fn consent(&mut self) -> Result<Consent, Failure> {
        if let Some(tunnel) = self.tunnel {
            tunnel.check_grant()?;
        }
        self.token =
            random_hex(16).map_err(|e| Failure::Setup(format!("生成配对令牌失败：{e}")))?;
        self.pin = random_pin().map_err(|e| Failure::Setup(format!("无法生成配对 PIN：{e}")))?;
        self.ctx
            .update_session(|s| s.stage = "正在向主机发送加密授权请求…".into());
        let certificate = gamestream::send_consent_request(
            self.identity,
            self.address,
            self.port,
            self.id,
            &self.token,
            &self.pin,
            &self.ctx.device_name(),
        )?;
        Ok(Consent {
            certificate,
            pin: self.pin.clone(),
        })
    }

    fn waiting(&mut self, confirmation: String) {
        let device_name = self.ctx.device_name();
        self.ctx.update_session(|s| {
            s.phase = ClientSessionPhase::Pairing;
            s.pairing_code = Some(confirmation);
            s.stage = format!("本机名称为「{device_name}」。确认两端的确认码一致后，在被控电脑上选择「允许连接」。");
        });
    }

    fn authorize(&mut self, certificate: &[u8]) -> Result<PairedHost, Failure> {
        if let Some(tunnel) = self.tunnel {
            tunnel.check_grant()?;
        }
        let info = self.gs.server_info_http(Duration::from_secs(6))?;
        let record = self.record(&info, certificate);
        self.gs.authorize(
            &self.pin,
            &self.token,
            certificate,
            self.ctx.request.cancel_flag(),
        )?;
        Ok(record)
    }

    fn save(&mut self, record: PairedHost) -> Result<(), Failure> {
        self.ctx.persist_paired(record).map_err(Failure::Setup)
    }

    fn confirm_lan(&mut self) -> Result<(), Failure> {
        self.gs.confirm_pairing(&self.token)?;
        Ok(())
    }
}

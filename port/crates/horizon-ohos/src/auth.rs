//! Microsoft account sign-in (OAuth 2.0 Device Code flow) for HarmonyOS NEXT.
//!
//! Mirrors upstream `docs/microsoft-account.md`:
//!   1. Device code request (`consumers` tenant, `XboxLive.signin offline_access`)
//!   2. Poll token endpoint until signed in, declined, expired, or cancelled
//!   3. Xbox Live (`user.auth.xboxlive.com`)
//!   4. XSTS (`xsts.auth.xboxlive.com`) with `XErr` mapping
//!   5. Minecraft (`api.minecraftservices.com/authentication/login_with_xbox`)
//!   6. Entitlements owner gate (`entitlements/mcstore`)
//!   7. Profile (`minecraft/profile`)
//!
//! Security rules:
//!   - Never log tokens, refresh tokens, or device codes.
//!   - Never hardcode another application's Azure client ID.
//!   - Secrets are handed off once to ArkTS for storage in `@kit.AssetStoreKit`.
//!   - Game launch receives a read-once `session-<rand>.json` file (mode 0600).

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

const MS_DEVICE_CODE_URL: &str =
    "https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode";
const MS_TOKEN_URL: &str = "https://login.microsoftonline.com/consumers/oauth2/v2.0/token";
const XBL_URL: &str = "https://user.auth.xboxlive.com/user/authenticate";
const XSTS_URL: &str = "https://xsts.auth.xboxlive.com/xsts/authorize";
const MC_LOGIN_URL: &str = "https://api.minecraftservices.com/authentication/login_with_xbox";
const MC_ENTITLEMENTS_URL: &str = "https://api.minecraftservices.com/entitlements/mcstore";
const MC_PROFILE_URL: &str = "https://api.minecraftservices.com/minecraft/profile";
const SCOPE: &str = "XboxLive.signin offline_access";
const RENEW_BEFORE_SECS: u64 = 3600;

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(15))
        .timeout_read(Duration::from_secs(30))
        .timeout_write(Duration::from_secs(15))
        .build()
}

#[derive(Clone, Debug, Default)]
pub struct PublicProfile {
    pub name: String,
    pub uuid: String,
    pub xuid: String,
    pub skin_url: String,
    pub owns_java: bool,
    pub mc_expires_at: u64,
    pub checked_at: u64,
}

#[derive(Clone, Debug, Default)]
struct Secrets {
    refresh_token: String,
    mc_access_token: String,
    mc_expires_at: u64,
    owns_java: bool,
}

#[derive(Clone, Debug, Default)]
struct AuthState {
    phase: String,
    client_id: String,
    user_code: String,
    verification_uri: String,
    message: String,
    error: String,
    profile: Option<PublicProfile>,
    secrets: Option<Secrets>,
    pending_secrets_json: Option<String>,
}

impl AuthState {
    fn new() -> Self {
        let env_client_id = std::env::var("HORIZON_MSA_CLIENT_ID")
            .ok()
            .or_else(|| option_env!("HORIZON_MSA_CLIENT_ID").map(str::to_owned))
            .map(|s| s.trim().to_owned())
            .unwrap_or_default();
        Self {
            phase: String::from("idle"),
            client_id: env_client_id,
            ..Default::default()
        }
    }

    fn public_json(&self) -> String {
        let profile = self.profile.as_ref().map(|p| {
            json!({
                "name": p.name,
                "uuid": p.uuid,
                "xuid": p.xuid,
                "skin_url": p.skin_url,
                "owns_java": p.owns_java,
                "mc_expires_at": p.mc_expires_at,
                "checked_at": p.checked_at,
            })
        });
        json!({
            "phase": self.phase,
            "client_id_configured": !self.client_id.trim().is_empty(),
            "user_code": self.user_code,
            "verification_uri": self.verification_uri,
            "message": self.message,
            "error": self.error,
            "profile": profile,
            "secret_pending": self.pending_secrets_json.is_some(),
        })
        .to_string()
    }
}

static STATE: LazyLock<Mutex<AuthState>> = LazyLock::new(|| Mutex::new(AuthState::new()));
static CANCEL: AtomicBool = AtomicBool::new(false);

pub fn set_client_id(client_id: String) {
    let trimmed = client_id.trim().to_owned();
    if let Ok(mut st) = STATE.lock() {
        st.client_id = trimmed;
    }
}

pub fn load_client_id_from_dir(home_dir: &Path) {
    if let Ok(text) = fs::read_to_string(home_dir.join("msa_client_id.txt")) {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            set_client_id(trimmed.to_owned());
        }
    }
}

pub fn current_client_id() -> String {
    STATE
        .lock()
        .map(|s| s.client_id.trim().to_owned())
        .unwrap_or_default()
}

pub fn get_state_json() -> String {
    STATE
        .lock()
        .map(|s| s.public_json())
        .unwrap_or_else(|_| json!({"phase":"error","error":"lock poisoned"}).to_string())
}

pub fn take_pending_secrets_json() -> String {
    STATE
        .lock()
        .ok()
        .and_then(|mut s| s.pending_secrets_json.take())
        .unwrap_or_default()
}

pub fn has_verified_owner() -> bool {
    STATE
        .lock()
        .ok()
        .is_some_and(|s| s.profile.as_ref().is_some_and(|p| p.owns_java) && s.secrets.is_some())
}

pub fn cancel() {
    CANCEL.store(true, Ordering::SeqCst);
}

pub fn sign_out() {
    CANCEL.store(true, Ordering::SeqCst);
    if let Ok(mut s) = STATE.lock() {
        s.phase = String::from("idle");
        s.user_code.clear();
        s.verification_uri.clear();
        s.message.clear();
        s.error.clear();
        s.profile = None;
        s.secrets = None;
        s.pending_secrets_json = None;
    }
}

fn set_error(msg: impl Into<String>) {
    let msg = msg.into();
    if let Ok(mut s) = STATE.lock() {
        s.phase = String::from("error");
        s.error = msg;
        s.user_code.clear();
        s.verification_uri.clear();
    }
}

fn set_message(msg: impl Into<String>) {
    if let Ok(mut s) = STATE.lock() {
        s.message = msg.into();
    }
}

fn read_json_response(resp: ureq::Response, label: &str) -> Result<Value, String> {
    resp.into_json::<Value>()
        .map_err(|e| format!("{label}: invalid JSON ({e})"))
}

fn post_form_json(
    http: &ureq::Agent,
    url: &str,
    form: &[(&str, &str)],
    label: &str,
) -> Result<(u16, Value), String> {
    match http.post(url).send_form(form) {
        Ok(resp) => {
            let status = resp.status();
            let body = read_json_response(resp, label)?;
            Ok((status, body))
        }
        Err(ureq::Error::Status(status, resp)) => {
            let body = read_json_response(resp, label).unwrap_or(Value::Null);
            Ok((status, body))
        }
        Err(ureq::Error::Transport(t)) => Err(format!("{label}: network error ({t})")),
    }
}

fn post_json_body(
    http: &ureq::Agent,
    url: &str,
    payload: &Value,
    label: &str,
) -> Result<(u16, Value), String> {
    match http
        .post(url)
        .set("Accept", "application/json")
        .send_json(payload.clone())
    {
        Ok(resp) => {
            let status = resp.status();
            let body = read_json_response(resp, label)?;
            Ok((status, body))
        }
        Err(ureq::Error::Status(status, resp)) => {
            let body = read_json_response(resp, label).unwrap_or(Value::Null);
            Ok((status, body))
        }
        Err(ureq::Error::Transport(t)) => Err(format!("{label}: network error ({t})")),
    }
}

fn get_json_bearer(
    http: &ureq::Agent,
    url: &str,
    bearer: &str,
    label: &str,
) -> Result<(u16, Value), String> {
    match http
        .get(url)
        .set("Authorization", &format!("Bearer {bearer}"))
        .set("Accept", "application/json")
        .call()
    {
        Ok(resp) => {
            let status = resp.status();
            let body = read_json_response(resp, label)?;
            Ok((status, body))
        }
        Err(ureq::Error::Status(status, resp)) => {
            let body = read_json_response(resp, label).unwrap_or(Value::Null);
            Ok((status, body))
        }
        Err(ureq::Error::Transport(t)) => Err(format!("{label}: network error ({t})")),
    }
}

fn xsts_error_message(xerr: u64) -> String {
    match xerr {
        2148916233 => "This Microsoft account has no Xbox profile yet. Sign in at xbox.com to create one.".into(),
        2148916235 => "Xbox Live is not available in this account's region.".into(),
        2148916236 | 2148916237 => "This Microsoft account requires adult verification on Xbox.".into(),
        2148916238 => "This is a child account and must be added to a family group first.".into(),
        _ => format!("XSTS authorization failed (XErr {xerr})."),
    }
}

fn exchange_from_ms_token(
    http: &ureq::Agent,
    ms_access_token: &str,
    refresh_token: String,
) -> Result<(PublicProfile, Secrets), String> {
    set_message("Authenticating with Xbox Live...");
    let xbl_payload = json!({
        "Properties": {
            "AuthMethod": "RPS",
            "SiteName": "user.auth.xboxlive.com",
            "RpsTicket": format!("d={ms_access_token}")
        },
        "RelyingParty": "http://auth.xboxlive.com",
        "TokenType": "JWT"
    });
    let (status, xbl) = post_json_body(http, XBL_URL, &xbl_payload, "Xbox Live")?;
    if status != 200 {
        return Err(format!("Xbox Live authentication failed (HTTP {status})."));
    }
    let xbl_token = xbl["Token"]
        .as_str()
        .ok_or("Xbox Live response missing Token")?;
    let uhs = xbl["DisplayClaims"]["xui"][0]["uhs"]
        .as_str()
        .ok_or("Xbox Live response missing user hash")?;

    set_message("Authorizing with XSTS...");
    let xsts_payload = json!({
        "Properties": {
            "SandboxId": "RETAIL",
            "UserTokens": [xbl_token]
        },
        "RelyingParty": "rp://api.minecraftservices.com/",
        "TokenType": "JWT"
    });
    let (status, xsts) = post_json_body(http, XSTS_URL, &xsts_payload, "XSTS")?;
    if status != 200 {
        if let Some(xerr) = xsts["XErr"].as_u64() {
            return Err(xsts_error_message(xerr));
        }
        return Err(format!("XSTS authorization failed (HTTP {status})."));
    }
    let xsts_token = xsts["Token"]
        .as_str()
        .ok_or("XSTS response missing Token")?;
    let xuid = xsts["DisplayClaims"]["xui"][0]["xid"]
        .as_str()
        .unwrap_or("")
        .to_owned();

    set_message("Signing in to Minecraft services...");
    let mc_payload = json!({
        "identityToken": format!("XBL3.0 x={uhs};{xsts_token}")
    });
    let (status, mc) = post_json_body(http, MC_LOGIN_URL, &mc_payload, "Minecraft login")?;
    if status == 403 {
        return Err(
            "This Azure app is not approved by Mojang yet (HTTP 403). Submit your Client ID at https://aka.ms/mce-reviewappid."
                .into(),
        );
    }
    if status != 200 {
        return Err(format!("Minecraft login failed (HTTP {status})."));
    }
    let mc_access_token = mc["access_token"]
        .as_str()
        .ok_or("Minecraft login response missing access_token")?
        .to_owned();
    let expires_in = mc["expires_in"].as_u64().unwrap_or(86400);
    let mc_expires_at = now_secs().saturating_add(expires_in);

    set_message("Checking Minecraft: Java Edition ownership...");
    let (status, ent) = get_json_bearer(http, MC_ENTITLEMENTS_URL, &mc_access_token, "Entitlements")?;
    if status != 200 {
        return Err(format!("Ownership check failed (HTTP {status})."));
    }
    let owns_java = ent["items"]
        .as_array()
        .is_some_and(|items| {
            items.iter().any(|item| {
                matches!(
                    item["name"].as_str(),
                    Some("game_minecraft" | "product_minecraft")
                )
            })
        });
    if !owns_java {
        return Err("This Microsoft account does not own Minecraft: Java Edition.".into());
    }

    set_message("Loading Minecraft profile...");
    let (status, prof) = get_json_bearer(http, MC_PROFILE_URL, &mc_access_token, "Profile")?;
    if status == 404 {
        return Err(
            "This account owns Minecraft: Java Edition but has no profile yet. Create one at minecraft.net first."
                .into(),
        );
    }
    if status != 200 {
        return Err(format!("Failed loading Minecraft profile (HTTP {status})."));
    }
    let uuid = prof["id"]
        .as_str()
        .ok_or("Minecraft profile missing id")?
        .to_owned();
    let name = prof["name"]
        .as_str()
        .ok_or("Minecraft profile missing name")?
        .to_owned();
    let skin_url = prof["skins"]
        .as_array()
        .and_then(|skins| {
            skins
                .iter()
                .find(|s| s["state"].as_str() == Some("ACTIVE"))
                .or_else(|| skins.first())
        })
        .and_then(|s| s["url"].as_str())
        .unwrap_or("")
        .to_owned();

    let profile = PublicProfile {
        name,
        uuid,
        xuid,
        skin_url,
        owns_java: true,
        mc_expires_at,
        checked_at: now_secs(),
    };
    let secrets = Secrets {
        refresh_token,
        mc_access_token,
        mc_expires_at,
        owns_java: true,
    };
    Ok((profile, secrets))
}

fn store_signed_in(profile: PublicProfile, secrets: Secrets) {
    let secrets_json = json!({
        "refresh_token": secrets.refresh_token,
        "mc_access_token": secrets.mc_access_token,
        "mc_expires_at": secrets.mc_expires_at,
        "owns_java": secrets.owns_java,
    })
    .to_string();
    if let Ok(mut s) = STATE.lock() {
        s.phase = String::from("signed_in");
        s.user_code.clear();
        s.verification_uri.clear();
        s.error.clear();
        s.message = format!("Signed in as {}", profile.name);
        s.profile = Some(profile);
        s.secrets = Some(secrets);
        s.pending_secrets_json = Some(secrets_json);
    }
}

pub fn start_device_code_flow(home_dir: PathBuf) {
    load_client_id_from_dir(&home_dir);
    let client_id = current_client_id();
    if client_id.is_empty() {
        set_error(
            "HORIZON_MSA_CLIENT_ID is not configured. Register your Azure app first and paste the Client ID in Settings.",
        );
        return;
    }
    CANCEL.store(false, Ordering::SeqCst);
    if let Ok(mut s) = STATE.lock() {
        s.phase = String::from("exchanging");
        s.error.clear();
        s.user_code.clear();
        s.verification_uri.clear();
        s.message = String::from("Requesting Microsoft sign-in code...");
    }

    let _ = std::thread::Builder::new()
        .name("HorizonAuth".into())
        .spawn(move || {
            let http = agent();
            let form = [("client_id", client_id.as_str()), ("scope", SCOPE)];
            let (status, dc) = match post_form_json(&http, MS_DEVICE_CODE_URL, &form, "Device code")
            {
                Ok(pair) => pair,
                Err(e) => {
                    set_error(e);
                    return;
                }
            };
            if status != 200 {
                let desc = dc["error_description"]
                    .as_str()
                    .or_else(|| dc["error"].as_str())
                    .unwrap_or("request rejected");
                set_error(format!("Microsoft device-code request failed (HTTP {status}): {desc}"));
                return;
            }
            let Some(device_code) = dc["device_code"].as_str().map(str::to_owned) else {
                set_error("Microsoft device-code response missing device_code");
                return;
            };
            let user_code = dc["user_code"].as_str().unwrap_or("").to_owned();
            let verification_uri = dc["verification_uri"]
                .as_str()
                .unwrap_or("https://www.microsoft.com/link")
                .to_owned();
            let mut interval = dc["interval"].as_u64().unwrap_or(5).max(1);
            let expires_in = dc["expires_in"].as_u64().unwrap_or(900);
            let deadline = now_secs().saturating_add(expires_in);

            if let Ok(mut s) = STATE.lock() {
                s.phase = String::from("awaiting_code");
                s.user_code = user_code;
                s.verification_uri = verification_uri;
                s.message = String::from("Open the link and enter the code to sign in.");
            }

            loop {
                for _ in 0..interval {
                    if CANCEL.load(Ordering::SeqCst) {
                        if let Ok(mut s) = STATE.lock() {
                            s.phase = String::from("idle");
                            s.user_code.clear();
                            s.verification_uri.clear();
                            s.message = String::from("Sign-in cancelled.");
                        }
                        return;
                    }
                    std::thread::sleep(Duration::from_secs(1));
                }
                if now_secs() >= deadline {
                    set_error("Sign-in code expired. Please try again.");
                    return;
                }
                let poll_form = [
                    ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                    ("client_id", client_id.as_str()),
                    ("device_code", device_code.as_str()),
                ];
                let (st, tok) = match post_form_json(&http, MS_TOKEN_URL, &poll_form, "OAuth token")
                {
                    Ok(pair) => pair,
                    Err(e) => {
                        set_error(e);
                        return;
                    }
                };
                if st == 200 {
                    let Some(ms_access) = tok["access_token"].as_str() else {
                        set_error("Microsoft token response missing access_token");
                        return;
                    };
                    let refresh = tok["refresh_token"].as_str().unwrap_or("").to_owned();
                    if let Ok(mut s) = STATE.lock() {
                        s.phase = String::from("exchanging");
                        s.user_code.clear();
                        s.verification_uri.clear();
                        s.message = String::from("Completing Xbox and Minecraft sign-in...");
                    }
                    match exchange_from_ms_token(&http, ms_access, refresh) {
                        Ok((profile, secrets)) => store_signed_in(profile, secrets),
                        Err(e) => set_error(e),
                    }
                    return;
                }
                match tok["error"].as_str().unwrap_or("") {
                    "authorization_pending" => continue,
                    "slow_down" => interval = interval.saturating_add(5),
                    "authorization_declined" => {
                        set_error("Sign-in was declined.");
                        return;
                    }
                    "expired_token" => {
                        set_error("Sign-in code expired. Please try again.");
                        return;
                    }
                    "bad_verification_code" => {
                        set_error("Invalid verification code.");
                        return;
                    }
                    other => {
                        let desc = tok["error_description"].as_str().unwrap_or(other);
                        set_error(format!("Microsoft sign-in failed: {desc}"));
                        return;
                    }
                }
            }
        });
}

pub fn restore_from_store(profile_json: &str, secrets_json: &str, home_dir: PathBuf) {
    load_client_id_from_dir(&home_dir);
    let Ok(p) = serde_json::from_str::<Value>(profile_json) else {
        return;
    };
    let Ok(sec) = serde_json::from_str::<Value>(secrets_json) else {
        return;
    };
    let profile = PublicProfile {
        name: p["name"].as_str().unwrap_or("").to_owned(),
        uuid: p["uuid"].as_str().unwrap_or("").to_owned(),
        xuid: p["xuid"].as_str().unwrap_or("").to_owned(),
        skin_url: p["skin_url"].as_str().unwrap_or("").to_owned(),
        owns_java: sec["owns_java"].as_bool().unwrap_or(false),
        mc_expires_at: sec["mc_expires_at"].as_u64().unwrap_or(0),
        checked_at: p["checked_at"].as_u64().unwrap_or(0),
    };
    let secrets = Secrets {
        refresh_token: sec["refresh_token"].as_str().unwrap_or("").to_owned(),
        mc_access_token: sec["mc_access_token"].as_str().unwrap_or("").to_owned(),
        mc_expires_at: sec["mc_expires_at"].as_u64().unwrap_or(0),
        owns_java: sec["owns_java"].as_bool().unwrap_or(false),
    };
    if profile.uuid.is_empty() || !secrets.owns_java {
        return;
    }
    let needs_refresh = secrets.mc_access_token.is_empty()
        || secrets.mc_expires_at <= now_secs().saturating_add(RENEW_BEFORE_SECS);
    if let Ok(mut s) = STATE.lock() {
        s.phase = String::from("signed_in");
        s.message = format!("Signed in as {}", profile.name);
        s.profile = Some(profile);
        s.secrets = Some(secrets.clone());
    }
    if needs_refresh && !secrets.refresh_token.is_empty() {
        let client_id = current_client_id();
        if !client_id.is_empty() {
            let _ = std::thread::Builder::new()
                .name("HorizonAuthRefresh".into())
                .spawn(move || {
                    let http = agent();
                    let form = [
                        ("grant_type", "refresh_token"),
                        ("client_id", client_id.as_str()),
                        ("refresh_token", secrets.refresh_token.as_str()),
                        ("scope", SCOPE),
                    ];
                    if let Ok((200, tok)) = post_form_json(&http, MS_TOKEN_URL, &form, "Refresh")
                        && let Some(ms_access) = tok["access_token"].as_str()
                    {
                        let next_refresh = tok["refresh_token"]
                            .as_str()
                            .unwrap_or(&secrets.refresh_token)
                            .to_owned();
                        match exchange_from_ms_token(&http, ms_access, next_refresh) {
                            Ok((profile, new_secrets)) => store_signed_in(profile, new_secrets),
                            Err(e) => {
                                if let Ok(mut s) = STATE.lock() {
                                    s.error = e;
                                }
                            }
                        }
                    }
                });
        }
    }
}

/// Writes a read-once session file (mode 0600) for `horizon-client --session-file`.
pub fn write_session_file(home_dir: &Path) -> Option<PathBuf> {
    let (profile, secrets) = {
        let guard = STATE.lock().ok()?;
        let p = guard.profile.clone()?;
        let sec = guard.secrets.clone()?;
        if !p.owns_java || sec.mc_access_token.is_empty() {
            return None;
        }
        (p, sec)
    };
    let sessions_dir = home_dir.join("sessions");
    fs::create_dir_all(&sessions_dir).ok()?;
    let mut rnd = [0u8; 16];
    getrandom::fill(&mut rnd).ok()?;
    let hex: String = rnd.iter().map(|b| format!("{b:02x}")).collect();
    let path = sessions_dir.join(format!("session-{hex}.json"));
    let payload = json!({
        "name": profile.name,
        "uuid": profile.uuid,
        "access_token": secrets.mc_access_token,
        "user_type": "msa",
        "xuid": profile.xuid,
    })
    .to_string();
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&path).ok()?;
    file.write_all(payload.as_bytes()).ok()?;
    file.flush().ok()?;
    Some(path)
}

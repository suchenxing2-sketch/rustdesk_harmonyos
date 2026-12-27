/// Resk split transport: retain the original offer on the signaling channel.
/// Only the outgoing OHOS relay socket may use the locally applied tunnel.
fn tunnel(host: &str) -> bool {
    let Some(label) = host.strip_suffix(".trycloudflare.com") else {
        return false;
    };
    (1..=63).contains(&label.len())
        && !label.starts_with('-')
        && !label.ends_with('-')
        && label.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn accepts_offer(offer: &str, id: &str, relay: &str, api: &str, mark: &str, digest: &str) -> bool {
    let host = offer.strip_suffix(":21117").unwrap_or(offer);
    let mut fields = mark.splitn(3, '|');
    host.parse::<std::net::Ipv4Addr>().is_ok()
        && tunnel(id)
        && tunnel(relay)
        && id != relay
        && api == format!("https://{id}")
        && fields.next().and_then(|s| s.parse::<u64>().ok()).is_some()
        && digest.len() == 64
        && fields.next() == Some(digest)
        && fields.next().is_some()
}

#[cfg(target_env = "ohos")]
pub(super) fn dial_endpoint(offer: &str) -> Option<String> {
    use super::{Config, LocalConfig, Sha256, Digest, use_ws};
    if !use_ws() {
        return None;
    }
    let mark = LocalConfig::get_option("resk-sync-applied");
    if mark.is_empty() {
        return None;
    }
    let id = Config::get_option("custom-rendezvous-server");
    let relay = Config::get_option("relay-server");
    let api = Config::get_option("api-server");
    let key = Config::get_option("key");
    if key.is_empty() {
        return None;
    }
    // Same compact JSON and SHA-256 as reskConfigFingerprint in Dart.
    // A consistency check, not a source authentication mechanism.
    let encoded = serde_json::to_vec(&("resk-config/1", "cloud", &id, &relay, &api, &key, true)).ok()?;
    let digest = hex::encode(Sha256::digest(&encoded));
    accepts_offer(offer, &id, &relay, &api, &mark, &digest)
        .then(|| format!("wss://{relay}/ws/relay"))
}

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "id-a.trycloudflare.com";
    const RELAY: &str = "relay-b.trycloudflare.com";
    const API: &str = "https://id-a.trycloudflare.com";
    #[test]
    fn native_offer_with_consistent_profile() {
        let d = "a".repeat(64);
        for addr in ["192.0.2.1", "192.0.2.1:21117"] {
            assert!(accepts_offer(addr, ID, RELAY, API, &format!("42|{d}|now"), &d));
        }
    }
    #[test]
    fn leave_unrelated_offers_untouched() {
        let d = "a".repeat(64);
        for addr in ["", "relay.example", "192.0.2.1:99", "ws://192.0.2.1"] {
            assert!(!accepts_offer(addr, ID, RELAY, API, &format!("42|{d}|now"), &d));
        }
    }
    #[test]
    fn reject_partial_or_unrelated_profiles() {
        let d = "a".repeat(64);
        let mark = format!("42|{d}|now");
        let ok = |r, a, m| accepts_offer("192.0.2.1", ID, r, a, m, &d);
        for relay in [ID, "bad.trycloudflare.com.example", "x.a.trycloudflare.com",
                      "evil/x.trycloudflare.com", "bad@x.trycloudflare.com", "-a.trycloudflare.com"] {
            assert!(!ok(relay, API, &mark));
        }
        assert!(!ok(RELAY, "http://id-a.trycloudflare.com", &mark));
        assert!(!ok(RELAY, API, "42|old"));
        assert!(!ok(RELAY, API, &format!("43|{}|now", "b".repeat(64))));
    }
}

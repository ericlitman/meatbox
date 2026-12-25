use serde::{de::Error, Deserialize, Deserializer, Serialize, Serializer};
use std::{cmp::Ordering, fmt, str::FromStr};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

macro_rules! wire_string {
    ($name:ident, $predicate:expr) => {
        #[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize)]
        pub struct $name(String);
        impl $name {
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
        impl FromStr for $name {
            type Err = &'static str;
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                if ($predicate)(s) {
                    Ok(Self(s.to_owned()))
                } else {
                    Err(concat!("invalid ", stringify!($name)))
                }
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                String::deserialize(d)?.parse().map_err(D::Error::custom)
            }
        }
    };
}

fn opaque(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_graphic())
}
wire_string!(RequestId, opaque);
wire_string!(WorkspaceId, opaque);
wire_string!(ProjectId, opaque);
wire_string!(ConversationId, opaque);
wire_string!(EventId, opaque);
wire_string!(AttachmentId, opaque);
wire_string!(ConsumerId, opaque);
wire_string!(DeviceId, opaque);
wire_string!(AccountId, opaque);
wire_string!(PublisherId, opaque);
wire_string!(AttemptId, opaque);
wire_string!(IdempotencyKey, |s: &str| !s.is_empty()
    && s.trim() == s
    && !s.chars().any(char::is_control));
wire_string!(ContentDigest, |s: &str| s.len() == 71
    && s.strip_prefix("sha256:").is_some_and(|hex| hex
        .bytes()
        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))));
wire_string!(CurrencyCode, |s: &str| s.len() == 3
    && s.bytes().all(|b| b.is_ascii_uppercase()));

fn encode_request_query(account_id: &AccountId, request_id: &RequestId) -> String {
    url::form_urlencoded::Serializer::new(String::new())
        .append_pair("account", account_id.as_str())
        .append_pair("id", request_id.as_str())
        .finish()
}

pub fn request_links(account_id: &AccountId, request_id: &RequestId) -> (String, String) {
    let query = encode_request_query(account_id, request_id);
    (
        format!("meatbox://request?{query}"),
        format!("https://meatbox.app/request#{query}"),
    )
}

pub fn card_url(account_id: &AccountId, request_id: &RequestId) -> String {
    request_links(account_id, request_id).0
}

pub fn open_url(account_id: &AccountId, request_id: &RequestId) -> String {
    request_links(account_id, request_id).1
}

wire_string!(SourceUrl, |link: &str| ThreadUrl::is_https(link, false));

wire_string!(ThreadUrl, |link: &str| link.len() <= ThreadUrl::MAX_BYTES
    && (ThreadUrl::is_t3(link) || ThreadUrl::is_https(link, true)));

impl ThreadUrl {
    const MAX_BYTES: usize = 2048;

    fn is_https(link: &str, require_path: bool) -> bool {
        let Some(rest) = link.strip_prefix("https://") else {
            return false;
        };
        let address = rest.split(['?', '#']).next().unwrap_or_default();
        let (host, path) = address.split_once('/').unwrap_or((address, ""));
        let target = &rest[host.len()..];
        !host.contains('%')
            && (!require_path || !path.trim_matches('/').is_empty())
            && target.matches('#').count() <= 1
            && !target.contains(['[', ']'])
            && crate::validate::valid_app_link(link)
    }

    pub fn t3_route(environment: &str, thread: &str) -> Option<String> {
        Some(format!(
            "t3-thread://v2/{}/{}",
            t3_segment(environment)?,
            t3_segment(thread)?
        ))
    }

    pub fn is_t3(link: &str) -> bool {
        link.strip_prefix("t3-thread://v2/")
            .and_then(|ids| ids.split_once('/'))
            .is_some_and(|(environment, thread)| canonical(environment) && canonical(thread))
    }
}

pub fn t3_segment(value: &str) -> Option<String> {
    if matches!(value, "" | "." | "..") || !value.bytes().all(|b| b.is_ascii_graphic()) {
        return None;
    }
    let mut encoded = String::new();
    for b in value.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
            encoded.push(b as char);
        } else {
            use std::fmt::Write;
            write!(encoded, "%{b:02X}").unwrap();
        }
    }
    Some(encoded)
}

fn canonical(encoded: &str) -> bool {
    let bytes = encoded.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let Some(byte) = encoded
                .get(i + 1..i + 3)
                .and_then(|hex| u8::from_str_radix(hex, 16).ok())
            else {
                return false;
            };
            decoded.push(byte);
            i += 3;
        } else {
            decoded.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(decoded)
        .ok()
        .and_then(|value| t3_segment(&value))
        .as_deref()
        == Some(encoded)
}

macro_rules! text_codec {
    ($name:ident) => {
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                String::deserialize(d)?.parse().map_err(D::Error::custom)
            }
        }
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
                s.collect_str(self)
            }
        }
    };
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Timestamp(OffsetDateTime);
text_codec!(Timestamp);
impl Timestamp {
    pub fn unix_nanos(self) -> i128 {
        self.0.unix_timestamp_nanos()
    }
}
impl FromStr for Timestamp {
    type Err = &'static str;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let b = s.as_bytes();
        if !(s.len() == 20 || (22..=30).contains(&s.len()) && b[19] == b'.')
            || b[10] != b'T'
            || !s.ends_with('Z')
            || b[17] > b'5'
        {
            return Err("invalid UTC timestamp");
        }
        OffsetDateTime::parse(s, &Rfc3339)
            .map(Self)
            .map_err(|_| "invalid UTC timestamp")
    }
}
impl fmt::Display for Timestamp {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(&self.0.format(&Rfc3339).map_err(|_| fmt::Error)?)
    }
}

#[derive(Clone, Copy, Debug)]
pub struct DecimalAmount {
    unscaled: i64,
    scale: u8,
}
text_codec!(DecimalAmount);
impl FromStr for DecimalAmount {
    type Err = &'static str;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let negative = s.starts_with('-');
        let digits = s.strip_prefix('-').unwrap_or(s);
        let (whole, frac) = digits.split_once('.').unwrap_or((digits, ""));
        if whole.is_empty()
            || (whole.len() > 1 && whole.starts_with('0'))
            || s.ends_with('.')
            || !whole
                .bytes()
                .chain(frac.bytes())
                .all(|b| b.is_ascii_digit())
        {
            return Err("invalid decimal");
        }
        let unscaled = s.replace('.', "").parse().map_err(|_| "decimal overflow")?;
        if unscaled == 0 && negative {
            return Err("negative zero");
        }
        Ok(Self {
            unscaled,
            scale: frac
                .len()
                .try_into()
                .map_err(|_| "decimal scale overflow")?,
        })
    }
}
impl fmt::Display for DecimalAmount {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        if self.unscaled < 0 {
            f.write_str("-")?;
        }
        let scale = self.scale as usize;
        let mut digits = format!(
            "{:0width$}",
            self.unscaled.unsigned_abs(),
            width = scale + 1
        );
        if scale > 0 {
            digits.insert(digits.len() - scale, '.');
        }
        f.write_str(&digits)
    }
}
impl DecimalAmount {
    pub fn unscaled(self) -> i64 {
        self.unscaled
    }
    pub fn scale(self) -> u8 {
        self.scale
    }
    pub(crate) fn cmp_product(self, other: Self, count: u32) -> Ordering {
        let a = i128::from(self.unscaled);
        let b = i128::from(other.unscaled) * i128::from(count);
        let sign = a.signum().cmp(&b.signum());
        if sign != Ordering::Equal || a == 0 {
            return sign;
        }
        let left = format!("{}{}", a.abs(), "0".repeat(other.scale as usize));
        let right = format!("{}{}", b.abs(), "0".repeat(self.scale as usize));
        let order = left.len().cmp(&right.len()).then(left.cmp(&right));
        if a < 0 {
            order.reverse()
        } else {
            order
        }
    }
}
impl PartialEq for DecimalAmount {
    fn eq(&self, other: &Self) -> bool {
        self.cmp_product(*other, 1).is_eq()
    }
}
impl Eq for DecimalAmount {}
impl Ord for DecimalAmount {
    fn cmp(&self, other: &Self) -> Ordering {
        self.cmp_product(*other, 1)
    }
}
impl PartialOrd for DecimalAmount {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MoneyAmount {
    pub currency: CurrencyCode,
    #[serde(deserialize_with = "nonnegative")]
    pub amount: DecimalAmount,
}
fn nonnegative<'de, D: Deserializer<'de>>(d: D) -> Result<DecimalAmount, D::Error> {
    let n = DecimalAmount::deserialize(d)?;
    if n.unscaled < 0 {
        Err(D::Error::custom("negative money"))
    } else {
        Ok(n)
    }
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MeasuredQuantity {
    pub value: DecimalAmount,
    #[serde(deserialize_with = "unit")]
    pub unit: String,
}
fn unit<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    let s = String::deserialize(d)?;
    if s.is_empty() {
        Err(D::Error::custom("empty unit"))
    } else {
        Ok(s)
    }
}
fn media_count<E: Error>(n: u64) -> Result<u64, E> {
    if n > i64::MAX as u64 {
        Err(E::custom("media count overflow"))
    } else {
        Ok(n)
    }
}
pub(crate) fn count<'de, D: Deserializer<'de>>(d: D) -> Result<u64, D::Error> {
    media_count(u64::deserialize(d)?)
}
pub(crate) fn optional_count<'de, D: Deserializer<'de>>(d: D) -> Result<Option<u64>, D::Error> {
    Option::<u64>::deserialize(d)?.map(media_count).transpose()
}
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "Coordinates")]
pub struct NormalizedPoint {
    x: f64,
    y: f64,
}
impl NormalizedPoint {
    pub fn new(x: f64, y: f64) -> Result<Self, &'static str> {
        if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
            return Err("invalid point");
        }
        Ok(Self {
            x: x + 0.0,
            y: y + 0.0,
        })
    }
    pub fn x(self) -> f64 {
        self.x
    }
    pub fn y(self) -> f64 {
        self.y
    }
}
#[derive(Deserialize)]
struct Coordinates {
    x: f64,
    y: f64,
}
impl TryFrom<Coordinates> for NormalizedPoint {
    type Error = &'static str;
    fn try_from(c: Coordinates) -> Result<Self, Self::Error> {
        Self::new(c.x, c.y)
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "BoxCoordinates")]
pub struct NormalizedBox {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}
impl NormalizedBox {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Result<Self, &'static str> {
        let origin = NormalizedPoint::new(x, y).map_err(|_| "invalid box")?;
        let inside = |start: f64, length: f64| length > 0.0 && start + length <= 1.0;
        if !inside(x, width) || !inside(y, height) {
            return Err("invalid box");
        }
        Ok(Self {
            x: origin.x,
            y: origin.y,
            width,
            height,
        })
    }
    pub fn x(self) -> f64 {
        self.x
    }
    pub fn y(self) -> f64 {
        self.y
    }
    pub fn width(self) -> f64 {
        self.width
    }
    pub fn height(self) -> f64 {
        self.height
    }
}
#[derive(Deserialize)]
struct BoxCoordinates {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}
impl TryFrom<BoxCoordinates> for NormalizedBox {
    type Error = &'static str;
    fn try_from(c: BoxCoordinates) -> Result<Self, Self::Error> {
        Self::new(c.x, c.y, c.width, c.height)
    }
}

#[test]
fn request_link_encoding() {
    for (account, id, pairs) in [
        ("acct_demo", "req_demo", "account=acct_demo&id=req_demo"),
        ("a+&=#", "r%2B*~", "account=a%2B%26%3D%23&id=r%252B*%7E"),
    ] {
        let account = account.parse().unwrap();
        let id = id.parse().unwrap();
        let (card, open) = request_links(&account, &id);
        assert_eq!(card, format!("meatbox://request?{pairs}"));
        assert_eq!(open, format!("https://meatbox.app/request#{pairs}"));
        assert_eq!(card_url(&account, &id), card);
        assert_eq!(open_url(&account, &id), open);
    }
}

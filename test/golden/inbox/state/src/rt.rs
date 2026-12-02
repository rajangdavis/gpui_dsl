// The runtime every generated state crate carries. Do not edit.

use std::collections::HashMap;
use std::fmt::Debug;
use std::hash::Hash;

pub trait Record: Clone + PartialEq + Debug {
    type Key: Clone + Eq + Hash + Debug;
    fn key(&self) -> Self::Key;
    /// The mask of fields that differ.
    fn diff(&self, other: &Self) -> u64;
}

pub enum Insert {
    New,
    /// The key existed; the mask of fields the new item changed (0: it was equal).
    Replaced(u64),
}

/// A list of records in insertion order, indexed by key.
#[derive(Clone, Debug)]
pub struct KeyedList<R: Record> {
    items: Vec<R>,
    index: HashMap<R::Key, usize>,
}

impl<R: Record> Default for KeyedList<R> {
    fn default() -> Self {
        Self::new()
    }
}

impl<R: Record> PartialEq for KeyedList<R> {
    fn eq(&self, other: &Self) -> bool {
        self.items == other.items
    }
}

impl<R: Record> KeyedList<R> {
    pub fn new() -> Self {
        KeyedList { items: Vec::new(), index: HashMap::new() }
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn iter(&self) -> std::slice::Iter<'_, R> {
        self.items.iter()
    }

    pub fn keys(&self) -> Vec<R::Key> {
        self.items.iter().map(|r| r.key()).collect()
    }

    pub fn get(&self, key: &R::Key) -> Option<&R> {
        self.index.get(key).map(|&i| &self.items[i])
    }

    /// The compiler never writes a key field through this, so the index stays valid.
    pub fn get_mut(&mut self, key: &R::Key) -> Option<&mut R> {
        match self.index.get(key) {
            Some(&i) => Some(&mut self.items[i]),
            None => None,
        }
    }

    pub fn insert(&mut self, item: R) -> Insert {
        match self.index.get(&item.key()) {
            Some(&i) => {
                let mask = self.items[i].diff(&item);
                self.items[i] = item;
                Insert::Replaced(mask)
            }
            None => {
                self.index.insert(item.key(), self.items.len());
                self.items.push(item);
                Insert::New
            }
        }
    }

    pub fn remove(&mut self, key: &R::Key) -> bool {
        let Some(i) = self.index.remove(key) else {
            return false;
        };
        self.items.remove(i);
        for (j, r) in self.items.iter().enumerate().skip(i) {
            self.index.insert(r.key(), j);
        }
        true
    }

    pub fn clear(&mut self) -> bool {
        let had = !self.items.is_empty();
        self.items.clear();
        self.index.clear();
        had
    }
}

/// Integer arithmetic as in Ruby, except that a result outside i64 stops the app with this message, in debug
/// and release builds alike (Ruby would make a bignum; a silently wrapped number is worse).
fn rb_overflow(a: i64, op: &str, b: i64) -> ! {
    panic!("integer overflow: {a} {op} {b} does not fit in i64 ({}..={})", i64::MIN, i64::MAX)
}

pub fn rb_add(a: i64, b: i64) -> i64 {
    a.checked_add(b).unwrap_or_else(|| rb_overflow(a, "+", b))
}

pub fn rb_sub(a: i64, b: i64) -> i64 {
    a.checked_sub(b).unwrap_or_else(|| rb_overflow(a, "-", b))
}

pub fn rb_mul(a: i64, b: i64) -> i64 {
    a.checked_mul(b).unwrap_or_else(|| rb_overflow(a, "*", b))
}

pub fn rb_neg(a: i64) -> i64 {
    a.checked_neg().unwrap_or_else(|| rb_overflow(0, "-", a))
}

pub fn rb_abs(a: i64) -> i64 {
    a.checked_abs().unwrap_or_else(|| panic!("integer overflow: {a}.abs does not fit in i64"))
}

/// Ruby's integer division and modulo floor; Rust's truncate. Dividing by 0 stops the app, as Ruby raises.
pub fn rb_div(a: i64, b: i64) -> i64 {
    if b == 0 {
        panic!("divided by 0: {a} / 0");
    }
    let q = a.checked_div(b).unwrap_or_else(|| rb_overflow(a, "/", b));

    if a % b != 0 && ((a < 0) != (b < 0)) {
        q - 1
    } else {
        q
    }
}

pub fn rb_mod(a: i64, b: i64) -> i64 {
    if b == 0 {
        panic!("divided by 0: {a} % 0");
    }
    // i64::MIN % -1 overflows in Rust; the remainder is 0.
    let r = a.checked_rem(b).unwrap_or(0);
    if r != 0 && ((r < 0) != (b < 0)) {
        r + b
    } else {
        r
    }
}

/// Ruby's String#hex: an optional sign and 0x, then hex digits up to the first other character; else 0.
pub fn rb_hex(s: &str) -> i64 {
    let t = s.trim_start();
    let (neg, t) = match t.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, t.strip_prefix('+').unwrap_or(t)),
    };
    let t = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")).unwrap_or(t);
    let mut v: i64 = 0;
    for c in t.chars() {
        let Some(d) = c.to_digit(16) else { break };
        v = v.wrapping_mul(16).wrapping_add(d as i64);
    }
    if neg {
        -v
    } else {
        v
    }
}

/// Ruby's String#delete_prefix.
pub fn rb_delete_prefix(s: &str, prefix: &str) -> String {
    s.strip_prefix(prefix).unwrap_or(s).to_string()
}

/// Ruby's String#rjust: pads on the left to `width` characters, repeating `pad`.
pub fn rb_rjust(s: &str, width: i64, pad: &str) -> String {
    let n = s.chars().count() as i64;
    if width <= n || pad.is_empty() {
        return s.to_string();
    }
    let fill: String = pad.chars().cycle().take((width - n) as usize).collect();
    format!("{fill}{s}")
}

/// Ruby's String#to_i: optional whitespace and sign, then decimal digits up to the first other character;
/// 0 when there are none, and saturating where Ruby would make a bignum.
pub fn rb_to_i(s: &str) -> i64 {
    let t = s.trim_start();
    let (neg, t) = match t.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, t.strip_prefix('+').unwrap_or(t)),
    };
    let mut n: i64 = 0;
    for c in t.chars().take_while(|c| c.is_ascii_digit()) {
        n = n.saturating_mul(10).saturating_add(c as i64 - '0' as i64);
    }
    if neg {
        -n
    } else {
        n
    }
}

/// Ruby's Float#round(digits).
pub fn rb_round(x: f64, digits: i64) -> f64 {
    let p = 10f64.powi(digits.clamp(-15, 15) as i32);
    (x * p).round() / p
}

/// The color with its HSL lightness inverted (dark <-> light), hue and saturation kept: each channel
/// becomes c + 255 - (max + min). Exact on 8-bit channels, and its own inverse.
pub fn invert(c: i64) -> i64 {
    let (r, g, b) = ((c >> 16) & 255, (c >> 8) & 255, c & 255);
    let s = 255 - (r.max(g).max(b) + r.min(g).min(b));
    ((r + s) << 16) | ((g + s) << 8) | (b + s)
}

/// `hsv(h, s, v)`: h in degrees, s and v in 0..=1 -> 0xRRGGBB.
pub fn hsv(h: f64, s: f64, v: f64) -> i64 {
    let c = v * s;
    let hp = h.rem_euclid(360.0) / 60.0;
    let x = c * (1.0 - (hp % 2.0 - 1.0).abs());
    let (r, g, b) = match hp as u32 {
        0 => (c, x, 0.0),
        1 => (x, c, 0.0),
        2 => (0.0, c, x),
        3 => (0.0, x, c),
        4 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    let m = v - c;
    let byte = |f: f64| ((f + m) * 255.0).round().clamp(0.0, 255.0) as i64;
    (byte(r) << 16) | (byte(g) << 8) | byte(b)
}

/// A color's (hue in degrees, saturation, brightness), the inverse of `hsv`.
fn hsv_parts(c: i64) -> (f64, f64, f64) {
    let r = ((c >> 16) & 255) as f64 / 255.0;
    let g = ((c >> 8) & 255) as f64 / 255.0;
    let b = (c & 255) as f64 / 255.0;
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let d = max - min;
    let h = if d == 0.0 {
        0.0
    } else if max == r {
        60.0 * ((g - b) / d).rem_euclid(6.0)
    } else if max == g {
        60.0 * ((b - r) / d + 2.0)
    } else {
        60.0 * ((r - g) / d + 4.0)
    };
    (h, if max == 0.0 { 0.0 } else { d / max }, max)
}

pub fn hue(c: i64) -> f64 {
    hsv_parts(c).0
}

pub fn saturation(c: i64) -> f64 {
    hsv_parts(c).1
}

pub fn brightness(c: i64) -> f64 {
    hsv_parts(c).2
}

/// WCAG 2 relative luminance of 0xRRGGBB.
pub fn luminance(c: i64) -> f64 {
    let ch = |v: i64| {
        let s = (v & 255) as f64 / 255.0;
        if s <= 0.03928 {
            s / 12.92
        } else {
            ((s + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * ch(c >> 16) + 0.7152 * ch(c >> 8) + 0.0722 * ch(c)
}

/// WCAG 2 contrast ratio of two 0xRRGGBB colors, 1.0 to 21.0. Text needs 4.5 (AA), large text and
/// non-text parts such as borders 3.0.
pub fn contrast(a: i64, b: i64) -> f64 {
    let (la, lb) = (luminance(a), luminance(b));
    (la.max(lb) + 0.05) / (la.min(lb) + 0.05)
}

/// Ruby's Integer#to_s(radix), for radix 2 to 36.

pub fn rb_to_s_radix(n: i64, radix: i64) -> String {
    if !(2..=36).contains(&radix) {
        return n.to_string();
    }
    if n == 0 {
        return "0".to_string();
    }
    let mut u = n.unsigned_abs();
    let mut out = Vec::new();
    while u > 0 {
        out.push(std::char::from_digit((u % radix as u64) as u32, radix as u32).unwrap());
        u /= radix as u64;
    }
    if n < 0 {
        out.push('-');
    }
    out.iter().rev().collect()
}

/// `data_path(rel)`: `rel` inside the app's data folder. GPUI_DSL_DATA_DIR overrides the base (tests); else
/// ~/Library/Application Support on macOS, %APPDATA% on Windows, $XDG_DATA_HOME or ~/.local/share elsewhere.
pub fn data_path(app: &str, rel: &str) -> String {
    use std::path::PathBuf;
    let home = || {
        std::env::var_os("HOME")
            .or_else(|| std::env::var_os("USERPROFILE"))
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."))
    };
    let base = if let Some(d) = std::env::var_os("GPUI_DSL_DATA_DIR") {
        PathBuf::from(d)
    } else if cfg!(target_os = "macos") {
        home().join("Library/Application Support")
    } else if cfg!(windows) {
        std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(home)
    } else {
        std::env::var_os("XDG_DATA_HOME").map(PathBuf::from).unwrap_or_else(|| home().join(".local/share"))
    };
    base.join(app).join(rel).to_string_lossy().into_owned()
}

/// `data_files(dir, ext)`: the names, without `ext`, of the files ending in `ext` in `dir` of the app's data
/// folder, sorted. Empty when the folder does not exist yet.
pub fn data_files(app: &str, dir: &str, ext: &str) -> Vec<String> {
    let mut out: Vec<String> = std::fs::read_dir(data_path(app, dir))
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| e.file_type().map(|t| t.is_file()).unwrap_or(false))
                .filter_map(|e| e.file_name().to_str().and_then(|n| n.strip_suffix(ext)).map(String::from))
                .filter(|n| !n.is_empty())
                .collect()
        })
        .unwrap_or_default();
    out.sort();
    out
}

/// One value of a flat JSON object: what `save` writes and `load` reads.
#[derive(Clone, Debug, PartialEq)]
pub enum JsonVal {
    Str(String),
    Num(f64),
    Bool(bool),
}

/// Writes `pairs` as one JSON object, creating the file's folder. False if it could not be written.
pub fn json_write_flat(path: &str, pairs: &[(&str, JsonVal)]) -> bool {
    let mut out = String::from("{\n");
    for (i, (k, v)) in pairs.iter().enumerate() {
        out.push_str("  ");
        json_str(&mut out, k);
        out.push_str(": ");
        match v {
            JsonVal::Str(s) => json_str(&mut out, s),
            JsonVal::Num(n) if n.fract() == 0.0 && n.abs() < 9.0e15 => out.push_str(&(*n as i64).to_string()),
            JsonVal::Num(n) => out.push_str(&n.to_string()),
            JsonVal::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        }
        out.push_str(if i + 1 < pairs.len() { ",\n" } else { "\n" });
    }
    out.push_str("}\n");
    let p = std::path::Path::new(path);
    if let Some(dir) = p.parent() {
        if !dir.as_os_str().is_empty() && std::fs::create_dir_all(dir).is_err() {
            return false;
        }
    }
    std::fs::write(p, out).is_ok()
}

fn json_str(out: &mut String, s: &str) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Reads a flat JSON object of strings, numbers and booleans. None if the file is missing or not one.
pub fn json_read_flat(path: &str) -> Option<HashMap<String, JsonVal>> {
    let text = std::fs::read_to_string(path).ok()?;
    let mut p = JsonParser { s: text.as_bytes(), i: 0 };
    p.ws();
    p.eat(b'{')?;
    let mut m = HashMap::new();
    p.ws();
    if p.peek() == Some(b'}') {
        return Some(m);
    }
    loop {
        p.ws();
        let k = p.string()?;
        p.ws();
        p.eat(b':')?;
        p.ws();
        let v = p.value()?;
        m.insert(k, v);
        p.ws();
        match p.next()? {
            b',' => continue,
            b'}' => return Some(m),
            _ => return None,
        }
    }
}

struct JsonParser<'a> {
    s: &'a [u8],
    i: usize,
}

impl<'a> JsonParser<'a> {
    fn peek(&self) -> Option<u8> {
        self.s.get(self.i).copied()
    }

    fn next(&mut self) -> Option<u8> {
        let c = self.peek()?;
        self.i += 1;
        Some(c)
    }

    fn ws(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\n' | b'\r' | b'\t')) {
            self.i += 1;
        }
    }

    fn eat(&mut self, c: u8) -> Option<()> {
        (self.next()? == c).then_some(())
    }

    fn string(&mut self) -> Option<String> {
        self.eat(b'"')?;
        let mut out = Vec::new();
        loop {
            match self.next()? {
                b'"' => return String::from_utf8(out).ok(),
                b'\\' => match self.next()? {
                    b'"' => out.push(b'"'),
                    b'\\' => out.push(b'\\'),
                    b'/' => out.push(b'/'),
                    b'n' => out.push(b'\n'),
                    b'r' => out.push(b'\r'),
                    b't' => out.push(b'\t'),
                    b'b' => out.push(8),
                    b'f' => out.push(12),
                    b'u' => {
                        let h = std::str::from_utf8(self.s.get(self.i..self.i + 4)?).ok()?;
                        self.i += 4;
                        let c = char::from_u32(u32::from_str_radix(h, 16).ok()?)?;
                        let mut b = [0; 4];
                        out.extend_from_slice(c.encode_utf8(&mut b).as_bytes());
                    }
                    _ => return None,
                },
                c => out.push(c),
            }
        }
    }

    fn value(&mut self) -> Option<JsonVal> {
        match self.peek()? {
            b'"' => self.string().map(JsonVal::Str),
            b't' if self.s.get(self.i..self.i + 4) == Some(&b"true"[..]) => {
                self.i += 4;
                Some(JsonVal::Bool(true))
            }
            b'f' if self.s.get(self.i..self.i + 5) == Some(&b"false"[..]) => {
                self.i += 5;
                Some(JsonVal::Bool(false))
            }
            _ => {
                let start = self.i;
                while matches!(self.peek(), Some(b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9')) {
                    self.i += 1;
                }
                std::str::from_utf8(&self.s[start..self.i]).ok()?.parse().ok().map(JsonVal::Num)
            }
        }
    }
}

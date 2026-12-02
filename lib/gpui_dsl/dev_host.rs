#![allow(unused_imports, unused_variables, unused_mut, unused_parens, dead_code, clippy::all)]
// The dev host's interpreter, in the app process (`--dev`, GPUI_DSL_DEV=1). Do not edit.
//
// Frames arrive on stdin as `F0 <JSON> F7` (TODO.md, "Dev host", "Frame format"): they put, delete or name the root
// of the interpreted views. The window then shows the root view's body, evaluated against the compiled app's state
// by name (State::dev_get / dev_keys / dev_item, Store::dev_act, dev_call, dev_component) and built as gpui elements.
//
// Two passes keep the borrows apart: `Builder` reads the state and turns the body into a `Built` tree of plain data
// (pure Rust: no gpui, so it is unit-tested below), then `realize` makes elements from it, creating the components.
// A bad frame or a failing render never panics: the view shows a red strip, `dev: <view>: <error>`, and stderr gets
// the same line.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::Read;
use std::path::PathBuf;
use std::time::Duration;

use gpui::{
    anchored, deferred, div, img, px, rgb, MouseDownEvent, AnyElement, App, AppContext, AsyncApp, ClickEvent, Context, Div, ElementId, Entity, FocusHandle,
    KeyDownEvent, Keystroke, Render,
    StyleRefinement, Subscription, WeakEntity, Window, prelude::*,
};
use gpui_component::{list::ListItem, tree::{TreeItem, TreeState}};
use serde_json::{Map, Value as J};

use crate::*;

// The interpreted components (dev_comp.rs), a child module so it reads this one's private parts.
#[path = "dev_comp.rs"]
mod dev_comp;
use dev_comp::CompHost;

// ---- frames ----

/// Splits stdin bytes into frames: the bytes between an F0 and the next F7. Bytes outside a frame are dropped, and an F0
/// inside one starts over (the JSON is ASCII, so neither byte can be part of it).
#[derive(Default)]
pub struct FrameSplitter {
    buf: Vec<u8>,
    open: bool,
}

impl FrameSplitter {
    const MAX: usize = 64 << 20;

    pub fn push(&mut self, bytes: &[u8]) -> Vec<Vec<u8>> {
        let mut out = Vec::new();
        for &b in bytes {
            match b {
                0xF0 => {
                    self.buf.clear();
                    self.open = true;
                }
                0xF7 => {
                    if self.open {
                        out.push(std::mem::take(&mut self.buf));
                        self.open = false;
                    }
                }
                _ if self.open => {
                    self.buf.push(b);
                    if self.buf.len() > Self::MAX {
                        self.buf.clear();
                        self.open = false;
                    }
                }
                _ => {}
            }
        }
        out
    }
}

/// Reads `r` to its end, handing each frame to `sink`; stops early when `sink` says false.
pub fn read_frames<R: Read>(mut r: R, mut sink: impl FnMut(Vec<u8>) -> bool) {
    let mut splitter = FrameSplitter::default();
    let mut chunk = [0u8; 8192];
    loop {
        let n = match r.read(&mut chunk) {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        for frame in splitter.push(&chunk[..n]) {
            if !sink(frame) {
                return;
            }
        }
    }
}

/// A frame's message.
#[derive(Debug, PartialEq)]
pub enum Msg {
    View { name: String, props: Vec<String>, body: J },
    Delete { name: String },
    Root { name: String },
    /// A theme token's value in the app file, to set as a bound view sets a field.
    Token { name: String, value: Val },
    /// `held`: each `held` of the app, as its modifier and the field that says whether it is down.
    Actions { actions: Vec<J>, typed: Option<String>, held: Vec<(String, String)> },
}

/// A frame that could not be taken: the view it names (or "frame") and why.
#[derive(Debug, PartialEq)]
pub struct FrameError {
    pub name: String,
    pub msg: String,
}

const MAX_DEPTH: usize = 32;
const EXPR_KEYS: &[&str] = &["i", "f", "s", "b", "state", "local", "item", "window", "call", "op", "cond", "interp", "method"];
/// The ARIA role names `GpuiDsl::ROLES` (ir.rb) may put on an interactive node.
const ROLES: &[&str] = &["button", "textbox", "combobox", "checkbox", "slider", "dialog", "list", "listitem", "link", "tab", "tabpanel", "menu", "menuitem", "group"];
const ELEMENTS: &[&str] = &["column", "row", "div", "dialog", "text", "image", "svg", "if", "each", "times", "view", "component", "select", "text_input", "paint", "tree"];

pub fn parse_frame(payload: &[u8]) -> Result<Msg, FrameError> {
    let fail = |name: &str, msg: String| FrameError { name: name.to_string(), msg };
    let v: J = serde_json::from_slice(payload).map_err(|e| fail("frame", format!("not JSON: {e}")))?;
    let m = v.as_object().ok_or_else(|| fail("frame", "a frame is a JSON object".into()))?;
    let name = m.get("name").and_then(J::as_str).unwrap_or("frame").to_string();
    let kind = m.get("k").and_then(J::as_str).ok_or_else(|| fail(&name, "a frame has a `k`".into()))?;
    let need_name = || m.get("name").and_then(J::as_str).map(String::from).ok_or_else(|| fail("frame", format!("`{kind}` needs a `name`")));
    match kind {
        "view" => {
            let name = need_name()?;
            let props = match m.get("props") {
                None => Vec::new(),
                Some(p) => p
                    .as_array()
                    .and_then(|a| a.iter().map(|s| s.as_str().map(String::from)).collect::<Option<Vec<_>>>())
                    .ok_or_else(|| fail(&name, "`props` is a list of names".into()))?,
            };
            let body = m.get("body").ok_or_else(|| fail(&name, "a view has a `body`".into()))?.clone();
            check_node(&body, 0).map_err(|e| fail(&name, e))?;
            Ok(Msg::View { name, props, body })
        }
        "delete" => Ok(Msg::Delete { name: need_name()? }),
        "root" => Ok(Msg::Root { name: need_name()? }),
        "token" => {
            let name = need_name()?;
            let value = m.get("value").and_then(|v| v.as_i64().map(Val::I).or_else(|| v.as_str().map(|s| Val::S(s.to_string()))));
            let value = value.ok_or_else(|| fail("frame", format!("token `{name}` needs a `value` (an integer or a string)")))?;
            Ok(Msg::Token { name, value })
        }
        "actions" => {
            let actions = m.get("actions").and_then(J::as_array).ok_or_else(|| fail("actions", "`actions` is a list".into()))?;
            let typed = m.get("typed").and_then(J::as_str).map(str::to_string);
            let held = m.get("held").and_then(J::as_array).into_iter().flatten()
                .filter_map(|h| Some((h.get(0)?.as_str()?.to_string(), h.get(1)?.as_str()?.to_string())))
                .collect();
            Ok(Msg::Actions { actions: actions.clone(), typed, held })
        }
        other => Err(fail(&name, format!("unknown frame `{other}`"))),
    }
}

fn str_of<'a>(m: &'a Map<String, J>, k: &str, what: &str) -> Result<&'a str, String> {
    m.get(k).and_then(J::as_str).ok_or_else(|| format!("{what} needs `{k}` (a string)"))
}

fn list_of<'a>(m: &'a Map<String, J>, k: &str, what: &str) -> Result<&'a Vec<J>, String> {
    m.get(k).and_then(J::as_array).ok_or_else(|| format!("{what} needs `{k}` (a list)"))
}

/// Checks an expression's shape, so a malformed one is refused with the frame and not at render time.
pub fn check_expr(e: &J, depth: usize) -> Result<(), String> {
    if depth > MAX_DEPTH {
        return Err("expression nested too deeply".into());
    }
    let m = e.as_object().ok_or_else(|| format!("an expression is an object, got {e}"))?;
    let key = EXPR_KEYS.iter().find(|k| m.contains_key(**k)).ok_or_else(|| format!("not an expression: {e}"))?;
    let sub = |x: &J| check_expr(x, depth + 1);
    let each = |k: &str| -> Result<(), String> {
        match m.get(k) {
            None => Ok(()),
            Some(a) => a.as_array().ok_or_else(|| format!("`{k}` is a list"))?.iter().try_for_each(sub),
        }
    };
    match *key {
        "i" => m["i"].as_i64().map(|_| ()).ok_or_else(|| "`i` is an integer".to_string()),
        "f" => m["f"].as_f64().map(|_| ()).ok_or_else(|| "`f` is a number".to_string()),
        "s" => m["s"].as_str().map(|_| ()).ok_or_else(|| "`s` is a string".to_string()),
        "b" => m["b"].as_bool().map(|_| ()).ok_or_else(|| "`b` is a bool".to_string()),
        "state" | "local" | "window" => m[*key].as_str().map(|_| ()).ok_or_else(|| format!("`{key}` is a name")),
        "item" => {
            m["item"].as_str().ok_or("`item` is a list name")?;
            str_of(m, "field", "an item")?;
            sub(m.get("key").ok_or("an item needs a `key`")?)
        }
        "call" => {
            m["call"].as_str().ok_or("`call` is a name")?;
            each("args")
        }
        "op" => {
            m["op"].as_str().ok_or("`op` is a name")?;
            list_of(m, "args", "an op")?.iter().try_for_each(sub)
        }
        "cond" => {
            sub(&m["cond"])?;
            sub(m.get("then").ok_or("a ternary needs `then`")?)?;
            sub(m.get("else").ok_or("a ternary needs `else`")?)
        }
        "interp" => m["interp"].as_array().ok_or("`interp` is a list")?.iter().try_for_each(sub),
        _ => {
            m["method"].as_str().ok_or("`method` is a name")?;
            match m.get("recv") {
                None | Some(J::Null) => {}
                Some(r) => sub(r)?,
            }
            each("args")
        }
    }
}

fn check_action(a: &J) -> Result<(), String> {
    let m = a.as_object().ok_or("an action is an object")?;
    str_of(m, "action", "an action")?;
    if let Some(args) = m.get("args") {
        args.as_array().ok_or("an action's `args` is a list")?.iter().try_for_each(|x| check_expr(x, 0))?;
    }
    Ok(())
}

fn check_nodes(v: Option<&J>, what: &str, depth: usize) -> Result<(), String> {
    match v {
        None => Ok(()),
        Some(a) => a.as_array().ok_or_else(|| format!("`{what}` is a list of elements"))?.iter().try_for_each(|n| check_node(n, depth)),
    }
}

/// Checks an element's shape and everything under it.
pub fn check_node(n: &J, depth: usize) -> Result<(), String> {
    if depth > MAX_DEPTH {
        return Err(format!("elements nested deeper than {MAX_DEPTH}"));
    }
    let m = n.as_object().ok_or("an element is an object")?;
    let el = str_of(m, "el", "an element")?;
    if !ELEMENTS.contains(&el) {
        return Err(format!("unknown element `{el}`"));
    }
    if let Some(r) = m.get("role") {
        let r = r.as_str().ok_or_else(|| format!("`{el}` role is a string"))?;
        if !ROLES.contains(&r) {
            return Err(format!("`{el}` has unknown role `{r}`"));
        }
    }
    if let Some(l) = m.get("label") {
        check_expr(l, 0)?;
    }
    check_look(m)?;
    if let Some(h) = m.get("hover") {
        check_look(h.as_object().ok_or("`hover` is an object")?)?;
    }
    if let Some(click) = m.get("on").and_then(|o| o.get("click")) {
        check_action(click)?;
    }
    if let Some(width) = m.get("on").and_then(|o| o.get("width")) {
        check_action(width)?;
    }
    if let Some(t) = m.get("transition") {
        let t = t.as_object().ok_or("`transition` is an object")?;
        if !t.get("ms").and_then(J::as_u64).is_some_and(|ms| ms > 0) {
            return Err("`transition` needs `ms`, at least 1".into());
        }
        if !matches!(t.get("ease").and_then(J::as_str), None | Some("linear" | "ease_in" | "ease_out" | "ease_in_out")) {
            return Err("`transition` ease is linear, ease_in, ease_out or ease_in_out".into());
        }
    }
    let sub = depth + 1;
    match el {
        "column" | "row" | "div" => check_nodes(m.get("children"), "children", sub),
        "dialog" => {
            m.get("on").and_then(|o| o.get("close")).ok_or("`dialog` needs an `on_close` action")?;
            check_nodes(m.get("children"), "children", sub)
        }
        "text" => {
            for mark in m.get("marks").and_then(J::as_array).into_iter().flatten() {
                for k in ["from", "count"] {
                    check_expr(mark.get(k).ok_or("a mark needs `from` and `count`")?, 0)?;
                }
                for k in ["bg", "color", "underline"] {
                    if let Some(c) = mark.get(k) {
                        check_expr(c, 0)?;
                    }
                }
            }
            if let Some(tokens) = m.get("tokens") {
                check_expr(tokens, 0)?;
            }
            for c in m.get("token_colors").and_then(J::as_array).into_iter().flatten().filter(|c| !c.is_null()) {
                check_expr(c, 0)?;
            }
            for click in ["click_char", "secondary_click_char"].iter().filter_map(|k| m.get("on").and_then(|o| o.get(*k))) {
                check_action(click)?;
            }
            check_expr(m.get("value").ok_or("`text` needs a `value`")?, 0)
        }
        "image" => check_expr(m.get("src").ok_or("`image` needs a `src`")?, 0),
        "svg" => {
            check_expr(m.get("src").ok_or("`svg` needs a `src`")?, 0)?;
            m.get("rotate").map_or(Ok(()), |r| check_expr(r, 0))
        }
        "if" => {
            check_expr(m.get("cond").ok_or("`if` needs a `cond`")?, 0)?;
            list_of(m, "then", "`if`")?;
            check_nodes(m.get("then"), "then", sub)?;
            check_nodes(m.get("else"), "else", sub)
        }
        "times" => {
            check_expr(m.get("count").ok_or("`times` needs a `count`")?, 0)?;
            str_of(m, "var", "`times`")?;
            list_of(m, "body", "`times`")?;
            check_nodes(m.get("body"), "body", sub)
        }
        "each" => {
            str_of(m, "list", "`each`")?;
            str_of(m, "var", "`each`")?;
            list_of(m, "body", "`each`")?;
            for step in m.get("steps").map(|s| s.as_array().ok_or("`steps` is a list")).transpose()?.into_iter().flatten() {
                let sm = step.as_object().ok_or("a step is an object")?;
                if !matches!(str_of(sm, "op", "a step")?, "select" | "reject" | "sort_by") {
                    return Err("a step is select, reject or sort_by".into());
                }
                str_of(sm, "var", "a step")?;
                check_expr(sm.get("body").ok_or("a step needs a `body`")?, 0)?;
            }
            check_nodes(m.get("body"), "body", sub)
        }
        "paint" => dev_comp::check_paint(m),
        "view" | "component" => {
            str_of(m, "name", el)?;
            if let Some(props) = m.get("props") {
                props.as_object().ok_or("`props` is an object")?.values().try_for_each(|x| check_expr(x, 0))?;
            }
            match m.get("on_change") {
                Some(a) if el == "component" => check_action(a),
                _ => Ok(()),
            }
        }
        "tree" => {
            str_of(m, "list", "`tree`")?;
            check_action(m.get("on_pick").ok_or("`tree` needs `on_pick`")?)
        }
        "text_input" => {
            for k in ["value"] {
                if let Some(v) = m.get(k) {
                    check_expr(v, 0)?;
                }
            }
            if let Some(a) = m.get("on_submit") {
                check_action(a)?;
            }
            Ok(())
        }
        _ => {
            match m.get("value") {
                Some(v) => check_expr(v, 0)?,
                None => {
                    str_of(m, "bind", "`select`")?;
                }
            }
            if let Some(o) = m.get("options") {
                check_expr(o, 0)?;
            }
            if let Some(menu) = m.get("menu") {
                let mm = menu.as_object().ok_or("`menu` is an object")?;
                check_look(mm)?;
                if let Some(ih) = mm.get("item_hover") {
                    check_expr(ih, 0)?;
                }
            }
            Ok(())
        }
    }
}

/// `flags` and `style` of an element (or of its hover): names, and expressions by style key.
fn check_look(m: &Map<String, J>) -> Result<(), String> {
    if let Some(flags) = m.get("flags") {
        flags.as_array().filter(|a| a.iter().all(J::is_string)).ok_or("`flags` is a list of names")?;
    }
    if let Some(style) = m.get("style") {
        for (k, v) in style.as_object().ok_or("`style` is an object")? {
            check_expr(v, 0).map_err(|e| format!("style `{k}`: {e}"))?;
        }
    }
    Ok(())
}

// ---- expressions ----

/// What an expression reads: the compiled app's state, by name.
pub trait Env {
    fn state(&self, name: &str) -> Option<Val>;
    fn item(&self, list: &str, key: &Val, field: &str) -> Option<Val>;
    fn keys(&self, list: &str) -> Vec<Val>;
    fn window(&self, axis: &str) -> Option<i64>;
    fn call(&self, name: &str, args: &[Val]) -> Result<Val, String>;
}

#[derive(Clone, Copy)]
pub struct Limits {
    pub steps: u64,
    pub depth: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Limits { steps: 1_000_000, depth: MAX_DEPTH }
    }
}

/// An evaluator over one render: the locals in scope, and the step and depth budgets.
pub struct Ev<'a> {
    env: &'a dyn Env,
    pub locals: Vec<(String, Val)>,
    steps: u64,
    depth: usize,
    limits: Limits,
}

/// A value as `"#{...}"` and `text` show it: the compiled app's `format!("{}")` / `to_string()`.
pub fn show(v: &Val) -> Result<String, String> {
    match v {
        Val::I(i) => Ok(i.to_string()),
        Val::F(f) => Ok(f.to_string()),
        Val::B(b) => Ok(b.to_string()),
        Val::S(s) => Ok(s.clone()),
        Val::L(_) => Err("a list cannot be shown as text".into()),
    }
}

fn int_op(op: &str, x: i64, y: i64) -> Result<Val, String> {
    let ovf = || format!("integer overflow: {x} {op} {y} does not fit in i64");
    Ok(match op {
        "+" => Val::I(x.checked_add(y).ok_or_else(ovf)?),
        "-" => Val::I(x.checked_sub(y).ok_or_else(ovf)?),
        "*" => Val::I(x.checked_mul(y).ok_or_else(ovf)?),
        "/" => {
            if y == 0 {
                return Err(format!("divided by 0: {x} / 0"));
            }
            let q = x.checked_div(y).ok_or_else(ovf)?;
            Val::I(if x % y != 0 && ((x < 0) != (y < 0)) { q - 1 } else { q })
        }
        "%" => {
            if y == 0 {
                return Err(format!("divided by 0: {x} % 0"));
            }
            let r = x.checked_rem(y).unwrap_or(0);
            Val::I(if r != 0 && ((r < 0) != (y < 0)) { r + y } else { r })
        }
        "==" => Val::B(x == y),
        "!=" => Val::B(x != y),
        "<" => Val::B(x < y),
        ">" => Val::B(x > y),
        "<=" => Val::B(x <= y),
        ">=" => Val::B(x >= y),
        _ => return Err(format!("no operator `{op}` on integers")),
    })
}

fn float_op(op: &str, x: f64, y: f64) -> Result<Val, String> {
    Ok(match op {
        "+" => Val::F(x + y),
        "-" => Val::F(x - y),
        "*" => Val::F(x * y),
        "/" => Val::F(x / y),
        "%" => Val::F(x % y),
        "==" => Val::B(x == y),
        "!=" => Val::B(x != y),
        "<" => Val::B(x < y),
        ">" => Val::B(x > y),
        "<=" => Val::B(x <= y),
        ">=" => Val::B(x >= y),
        _ => return Err(format!("no operator `{op}` on floats")),
    })
}

/// A binary operator with the compiled app's meaning: both sides the same type, checked i64, floor division.
pub fn binop(op: &str, a: &Val, b: &Val) -> Result<Val, String> {
    match (a, b) {
        (Val::I(x), Val::I(y)) => int_op(op, *x, *y),
        (Val::F(x), Val::F(y)) => float_op(op, *x, *y),
        (Val::S(x), Val::S(y)) => Ok(match op {
            "+" => Val::S(format!("{x}{y}")),
            "==" => Val::B(x == y),
            "!=" => Val::B(x != y),
            "<" => Val::B(x < y),
            ">" => Val::B(x > y),
            "<=" => Val::B(x <= y),
            ">=" => Val::B(x >= y),
            _ => return Err(format!("no operator `{op}` on strings")),
        }),
        (Val::B(x), Val::B(y)) => match op {
            "==" => Ok(Val::B(x == y)),
            "!=" => Ok(Val::B(x != y)),
            _ => Err(format!("`{op}` needs numbers or strings, got bools")),
        },
        _ if std::mem::discriminant(a) != std::mem::discriminant(b) => {
            Err(format!("`{op}` needs both sides the same type, got {} and {} (convert with .to_f or .to_i)", a.kind(), b.kind()))
        }
        _ => Err(format!("`{op}` does not work on lists")),
    }
}

fn one<'v>(name: &str, args: &'v [Val]) -> Result<&'v Val, String> {
    match args {
        [a] => Ok(a),
        _ => Err(format!("`{name}` takes one argument, got {}", args.len())),
    }
}

fn two<'v>(name: &str, args: &'v [Val]) -> Result<(&'v Val, &'v Val), String> {
    match args {
        [a, b] => Ok((a, b)),
        _ => Err(format!("`{name}` takes two arguments, got {}", args.len())),
    }
}

fn none(name: &str, args: &[Val]) -> Result<(), String> {
    if args.is_empty() { Ok(()) } else { Err(format!("`{name}` takes no arguments, got {}", args.len())) }
}

/// `contrast(a, b)`, `invert(c)` and the rest of the color and maths functions: the compiled runtime's own.
fn function(name: &str, args: &[Val]) -> Result<Val, String> {
    match name {
        "contrast" => {
            let (a, b) = two(name, args)?;
            Ok(Val::F(contrast(a.as_i64()?, b.as_i64()?)))
        }
        "invert" => Ok(Val::I(invert(one(name, args)?.as_i64()?))),
        "hsv" => match args {
            [h, s, v] => Ok(Val::I(hsv(h.as_f64()?, s.as_f64()?, v.as_f64()?))),
            _ => Err(format!("`hsv` takes three arguments, got {}", args.len())),
        },
        "hue" => Ok(Val::F(hue(one(name, args)?.as_i64()?))),
        "saturation" => Ok(Val::F(saturation(one(name, args)?.as_i64()?))),
        "brightness" => Ok(Val::F(brightness(one(name, args)?.as_i64()?))),
        "sin" => Ok(Val::F(one(name, args)?.as_f64()?.sin())),
        "cos" => Ok(Val::F(one(name, args)?.as_f64()?.cos())),
        "sqrt" => Ok(Val::F(one(name, args)?.as_f64()?.sqrt())),
        _ => Err(format!("no function `{name}`")),
    }
}

fn string_method(name: &str, s: &str, args: &[Val]) -> Result<Val, String> {
    match name {
        "size" | "length" => none(name, args).map(|_| Val::I(s.chars().count() as i64)),
        "empty?" => none(name, args).map(|_| Val::B(s.is_empty())),
        "upcase" => none(name, args).map(|_| Val::S(s.to_uppercase())),
        "downcase" => none(name, args).map(|_| Val::S(s.to_lowercase())),
        "to_s" => none(name, args).map(|_| Val::S(s.to_string())),
        "hex" => none(name, args).map(|_| Val::I(rb_hex(s))),
        "to_i" => none(name, args).map(|_| Val::I(rb_to_i(s))),
        "delete_prefix" => Ok(Val::S(rb_delete_prefix(s, one(name, args)?.as_str()?))),
        "rjust" => {
            let (w, p) = two(name, args)?;
            Ok(Val::S(rb_rjust(s, w.as_i64()?, p.as_str()?)))
        }
        "include?" => Ok(Val::B(s.contains(one(name, args)?.as_str()?))),
        "start_with?" => Ok(Val::B(s.starts_with(one(name, args)?.as_str()?))),
        "end_with?" => Ok(Val::B(s.ends_with(one(name, args)?.as_str()?))),
        _ => Err(format!("strings have no `{name}` here")),
    }
}

fn number_method(name: &str, recv: &Val, args: &[Val]) -> Result<Val, String> {
    let same = |a: &Val| -> Result<(), String> {
        if std::mem::discriminant(a) == std::mem::discriminant(recv) { Ok(()) } else { Err(format!("`{name}` needs {}, got {}", recv.kind(), a.kind())) }
    };
    match (name, recv) {
        ("to_s", Val::I(i)) if args.len() == 1 => Ok(Val::S(rb_to_s_radix(*i, args[0].as_i64()?))),
        ("max" | "min", _) if args.len() == 1 => {
            same(&args[0])?;
            Ok(match (recv, &args[0]) {
                (Val::I(a), Val::I(b)) => Val::I(if name == "max" { *a.max(b) } else { *a.min(b) }),
                (Val::F(a), Val::F(b)) => Val::F(if name == "max" { a.max(*b) } else { a.min(*b) }),
                _ => return Err(format!("`{name}` needs numbers, got {}", recv.kind())),
            })
        }
        ("clamp", _) if args.len() == 2 => {
            same(&args[0])?;
            same(&args[1])?;
            match (recv, &args[0], &args[1]) {
                (Val::I(a), Val::I(lo), Val::I(hi)) if lo <= hi => Ok(Val::I(*a.clamp(lo, hi))),
                (Val::F(a), Val::F(lo), Val::F(hi)) if lo <= hi => Ok(Val::F(a.clamp(*lo, *hi))),
                (Val::I(_) | Val::F(_), _, _) => Err("`clamp` needs min <= max".into()),
                _ => Err(format!("`clamp` needs numbers, got {}", recv.kind())),
            }
        }
        ("round", Val::F(f)) if args.len() == 1 => Ok(Val::F(rb_round(*f, args[0].as_i64()?))),
        _ => {
            none(name, args).map_err(|e| format!("{} (on {})", e, recv.kind()))?;
            match (name, recv) {
                ("to_s", v) => show(v).map(Val::S),
                ("to_f", Val::I(i)) => Ok(Val::F(*i as f64)),
                ("to_i", Val::F(f)) => Ok(Val::I(*f as i64)),
                ("abs", Val::I(i)) => i.checked_abs().map(Val::I).ok_or_else(|| format!("integer overflow: {i}.abs does not fit in i64")),
                ("abs", Val::F(f)) => Ok(Val::F(f.abs())),
                ("round", Val::F(f)) => Ok(Val::I(f.round() as i64)),
                _ => Err(format!("{} has no `{name}` here", recv.kind())),
            }
        }
    }
}

impl<'a> Ev<'a> {
    pub fn new(env: &'a dyn Env, limits: Limits) -> Self {
        Ev { env, locals: Vec::new(), steps: 0, depth: 0, limits }
    }

    /// Counts one unit of work against the render's budget.
    pub fn step(&mut self) -> Result<(), String> {
        self.steps += 1;
        if self.steps > self.limits.steps {
            return Err(format!("step budget of {} exhausted", self.limits.steps));
        }
        Ok(())
    }

    pub fn eval(&mut self, e: &J) -> Result<Val, String> {
        self.step()?;
        if self.depth >= self.limits.depth {
            return Err(format!("expression nested deeper than {}", self.limits.depth));
        }
        self.depth += 1;
        let r = self.eval_inner(e);
        self.depth -= 1;
        r
    }

    fn args(&mut self, e: &J) -> Result<Vec<Val>, String> {
        match e.get("args").and_then(J::as_array) {
            None => Ok(Vec::new()),
            Some(a) => a.iter().map(|x| self.eval(x)).collect(),
        }
    }

    fn eval_inner(&mut self, e: &J) -> Result<Val, String> {
        let m = e.as_object().ok_or_else(|| format!("an expression is an object, got {e}"))?;
        if let Some(v) = m.get("i") {
            return v.as_i64().map(Val::I).ok_or_else(|| "`i` is an integer".to_string());
        }
        if let Some(v) = m.get("f") {
            return v.as_f64().map(Val::F).ok_or_else(|| "`f` is a number".to_string());
        }
        if let Some(v) = m.get("s") {
            return v.as_str().map(|s| Val::S(s.to_string())).ok_or_else(|| "`s` is a string".to_string());
        }
        if let Some(v) = m.get("b") {
            return v.as_bool().map(Val::B).ok_or_else(|| "`b` is a bool".to_string());
        }
        if let Some(n) = m.get("state").and_then(J::as_str) {
            return self.env.state(n).ok_or_else(|| format!("no state `{n}`"));
        }
        if let Some(n) = m.get("local").and_then(J::as_str) {
            return self.locals.iter().rev().find(|(k, _)| k == n).map(|(_, v)| v.clone()).ok_or_else(|| format!("unknown name `{n}`"));
        }
        if let Some(list) = m.get("item").and_then(J::as_str) {
            let key = self.eval(m.get("key").ok_or("an item needs a `key`")?)?;
            let field = m.get("field").and_then(J::as_str).ok_or("an item needs a `field`")?;
            return self.env.item(list, &key, field).ok_or_else(|| format!("no field `{list}[{}].{field}`", show(&key).unwrap_or_default()));
        }
        if let Some(axis) = m.get("window").and_then(J::as_str) {
            return self.env.window(axis).map(Val::I).ok_or_else(|| format!("no window size `{axis}`"));
        }
        if let Some(name) = m.get("call").and_then(J::as_str) {
            let args = self.args(e)?;
            return self.env.call(name, &args);
        }
        if let Some(op) = m.get("op").and_then(J::as_str) {
            let raw = m.get("args").and_then(J::as_array).ok_or("an op needs `args`")?;
            return self.op(op, raw);
        }
        if let Some(c) = m.get("cond") {
            let pick = if self.eval(c)?.as_bool()? { "then" } else { "else" };
            return self.eval(m.get(pick).ok_or_else(|| format!("a ternary needs `{pick}`"))?);
        }
        if let Some(parts) = m.get("interp").and_then(J::as_array) {
            let mut out = String::new();
            for p in parts {
                out.push_str(&show(&self.eval(p)?)?);
            }
            return Ok(Val::S(out));
        }
        if let Some(name) = m.get("method").and_then(J::as_str) {
            // A list is not a Val: its size, emptiness and keys come from the keys the state holds.
            if let Some(list) = m.get("recv").and_then(|r| r.get("state")).and_then(J::as_str).filter(|l| self.env.state(l).is_none()) {
                let args = self.args(e)?;
                let keys = self.env.keys(list);
                return match name {
                    "size" | "length" | "count" => none(name, &args).map(|_| Val::I(keys.len() as i64)),
                    "empty?" => none(name, &args).map(|_| Val::B(keys.is_empty())),
                    "key?" => Ok(Val::B(keys.contains(one(name, &args)?))),
                    _ => Err(format!("lists have no `{name}` here")),
                };
            }
            let recv = match m.get("recv") {
                None | Some(J::Null) => None,
                Some(r) => Some(self.eval(r)?),
            };
            let args = self.args(e)?;
            return match recv {
                None => function(name, &args),
                Some(Val::S(s)) => string_method(name, &s, &args),
                Some(Val::L(_)) => Err(format!("lists have no `{name}` here")),
                Some(v) => number_method(name, &v, &args),
            };
        }
        Err(format!("not an expression: {e}"))
    }

    fn op(&mut self, op: &str, raw: &[J]) -> Result<Val, String> {
        match (op, raw) {
            ("&&" | "||", [a, b]) => {
                let l = self.eval(a)?.as_bool()?;
                if l == (op == "||") {
                    return Ok(Val::B(l));
                }
                Ok(Val::B(self.eval(b)?.as_bool()?))
            }
            ("!", [a]) => Ok(Val::B(!self.eval(a)?.as_bool()?)),
            ("-" | "-@" | "neg", [a]) => match self.eval(a)? {
                Val::I(i) => i.checked_neg().map(Val::I).ok_or_else(|| format!("integer overflow: 0 - {i} does not fit in i64")),
                Val::F(f) => Ok(Val::F(-f)),
                v => Err(format!("cannot negate {}", v.kind())),
            },
            (_, [a, b]) => {
                let (x, y) = (self.eval(a)?, self.eval(b)?);
                binop(op, &x, &y)
            }
            _ => Err(format!("`{op}` with {} argument(s)", raw.len())),
        }
    }
}

// ---- pass 1: the body as plain data ----

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    Col,
    Row,
    Div,
}

/// One style key with its value. The lowerer has already turned the spacing scale into pixels, and keywords into flags.
#[derive(Clone, Debug, PartialEq)]
pub struct Sty {
    pub key: String,
    pub val: Val,
}

/// An element's look and behavior, resolved against the state.
#[derive(Clone, Debug, PartialEq)]
pub struct Spec {
    pub kind: Kind,
    pub flags: Vec<String>,
    pub style: Vec<Sty>,
    pub hover: Vec<Sty>,
    pub hover_flags: Vec<String>,
    pub click: Option<(String, Vec<Val>)>,
    /// `on_width:`: the action run with how many characters fit across the element, when that number changes.
    pub width: Option<(String, Vec<Val>)>,
    /// `transition:`: milliseconds and the easing name; the style moves to a new value over that time (Tweens).
    pub transition: Option<(u64, String)>,
    /// Where it is in the tree: its element id, and a component's identity across renders.
    pub id: String,
    /// The view it came from, for error strips.
    pub view: String,
    /// On a `virtual: true` list's box: the rows it leaves out, and its jump.
    pub list: Option<List>,
}

/// A `virtual: true` list's box holds only the rows near the view (`list_rows`); two empty boxes stand for the rest.
#[derive(Clone, Debug, PartialEq)]
pub struct List {
    /// The height in pixels of the rows left out above the built ones, and of those below.
    pub above: f32,
    pub below: f32,
    /// A new `scroll_to:` row: its key (as text) and how far the list is scrolled to show it (DevRoot::scrolls).
    pub jump: Option<(String, f32)>,
    /// Rows are left out before the height of a row is known: the next frame knows it.
    pub again: bool,
}

/// What the last frame knows of a virtual list: how far it is scrolled, its height and the height of a row in pixels
/// (0 before its first paint), and the `scroll_to:` key it last jumped to.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Scrolled {
    pub top: f32,
    pub height: f32,
    pub row: f32,
    pub key: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Built {
    Box(Spec, Vec<Built>),
    Text(Spec, String),
    /// A `text` with `marks:` or `tokens:`: each mark's first character, how many, its background, its text
    /// color and whether it is underlined; then the line's tokens and the color of each kind of token (`text_marks`). Last, `on_click_char:`: the
    /// action a press on the text runs, with the character pressed on (counted from 0) after its arguments.
    Marked(Spec, String, Vec<(i64, i64, Option<i64>, Option<i64>, bool)>, String, Vec<Option<i64>>, Option<(String, Vec<Val>)>, Option<(String, Vec<Val>)>),
    Image(Spec, String),
    /// A `dialog`: its box (a column), its children, and the action a press on the dimmed window runs.
    Dialog { spec: Spec, kids: Vec<Built>, close: (String, Vec<Val>) },
    /// An `svg`: its path and its turn in degrees.
    Svg(Spec, String, f64),
    Comp { spec: Spec, name: String, props: Vec<(String, Val)>, on_change: Option<(String, Vec<Val>)> },
    Stub { spec: Spec, shown: String, arrow: bool },
    /// A `text_input`: `bind` its state field, `shown` the text it follows (`value:` while not focused, or the bound
    /// field), and the action Enter runs with the text appended.
    Input { spec: Spec, placeholder: String, bind: Option<String>, shown: Option<String>, on_submit: Option<(String, Vec<Val>)> },
    /// A `tree`: the rows of its list as (key, label, parent), and the action a click on a node runs with its key appended.
    Tree { spec: Spec, nodes: Vec<(String, String, String)>, on_pick: (String, Vec<Val>) },
    /// A `select`: the shown value; `options` only while its element id is in `Builder::open` (read when the list opens).
    /// `bind` is None for a `value:` select, which only runs `on_change`.
    Select { spec: Spec, bind: Option<String>, shown: String, options: Vec<String>, on_change: Option<(String, Vec<Val>)>, menu: Option<(Vec<String>, Vec<Sty>, Option<u32>)> },
    Strip(String),
    /// An interpreted component at its use site (dev_comp.rs): the box around its root.
    IComp { spec: Spec, root: Box<Built> },
    /// A box of an interpreted component's body that is its root, has a `ref:` or mouse events.
    Cbox { spec: Spec, kids: Vec<Built>, ext: dev_comp::CExt },
    /// A component's `paint`: its statements and the names it had when the component rendered.
    Paint { spec: Spec, params: Vec<String>, body: dev_comp::Shared<Vec<J>>, locals: Vec<(String, Val)>, comp: dev_comp::Shared<dev_comp::CompCtx> },
}

/// A `tree` kept across renders (DevRoot::trees): gpui-component's state, the rows it was last given, and the items
/// made from them, which hold whether each node is open (the tree's own copies share that with these).
type TreeKept = (Entity<TreeState>, Vec<(String, String, String)>, Vec<TreeItem>);

/// The keys of the open nodes among `items` and everything under them.
fn open_ids(items: &[TreeItem], out: &mut HashSet<String>) {
    for item in items {
        if item.is_expanded() {
            out.insert(item.id.to_string());
        }
        open_ids(&item.children, out);
    }
}

/// The rows under `parent` as tree items, each with the rows under it; a node in `open` starts open. Rows that are
/// under one another in a ring are cut off at MAX_DEPTH.
fn tree_items(nodes: &[(String, String, String)], parent: &str, open: &HashSet<String>, depth: usize) -> Vec<TreeItem> {
    if depth > MAX_DEPTH {
        return Vec::new();
    }
    nodes
        .iter()
        .filter(|(id, _, under)| under == parent && id != parent)
        .map(|(id, label, _)| TreeItem::new(id.clone(), label.clone()).children(tree_items(nodes, id, open, depth + 1)).expanded(open.contains(id)))
        .collect()
}

/// A view the host interprets.
#[derive(Clone)]
pub struct ViewDef {
    pub props: Vec<String>,
    pub body: J,
}

/// `Knob` -> `knob`, `ColorPicker` -> `color_picker` (GpuiDsl.snake): the name `dev_component` knows a component by.
pub fn snake(name: &str) -> String {
    let mut out = String::new();
    let mut prev: Option<char> = None;
    for c in name.chars() {
        if c.is_ascii_uppercase() && prev.is_some_and(|p| p.is_ascii_lowercase() || p.is_ascii_digit()) {
            out.push('_');
        }
        out.extend(c.to_lowercase());
        prev = Some(c);
    }
    out
}

pub struct Builder<'a> {
    pub ev: Ev<'a>,
    views: &'a HashMap<String, ViewDef>,
    frame_errors: &'a BTreeMap<String, String>,
    /// Errors met while building, one `dev: <view>: <error>` line each.
    pub errors: Vec<String>,
    /// The interpreted views being built, innermost last.
    stack: Vec<String>,
    /// Where the build is: view names, child indexes, each-iteration keys.
    path: Vec<String>,
    /// How deep in elements the current view is.
    nest: usize,
    /// Element ids of the `select`s whose list is open.
    pub open: HashSet<String>,
    /// The interpreted components (dev_comp.rs); None builds every component through `dev_component`.
    pub icomps: Option<&'a CompHost>,
    /// Each virtual list as the last frame left it, by its box's element id (DevRoot::scrolls).
    pub scrolled: HashMap<String, Scrolled>,
}

impl<'a> Builder<'a> {
    pub fn new(env: &'a dyn Env, views: &'a HashMap<String, ViewDef>, frame_errors: &'a BTreeMap<String, String>, limits: Limits) -> Self {
        Builder { ev: Ev::new(env, limits), views, frame_errors, errors: Vec::new(), stack: Vec::new(), path: Vec::new(), nest: 0, open: HashSet::new(), icomps: None, scrolled: HashMap::new() }
    }

    fn strip(&mut self, view: &str, err: &str) -> Built {
        let line = format!("dev: {view}: {err}");
        self.errors.push(line.clone());
        Built::Strip(line)
    }

    fn here(&self) -> String {
        self.path.join("/")
    }

    /// The root view, or a strip saying why not.
    pub fn root(&mut self, name: &str) -> Built {
        self.view(name, &Map::new())
    }

    /// An interpreted view by name, its props evaluated in the caller's scope; any error becomes this view's strip.
    fn view(&mut self, name: &str, props: &Map<String, J>) -> Built {
        match self.view_inner(name, props) {
            Ok(b) => b,
            Err(e) => self.strip(name, &e),
        }
    }

    fn view_inner(&mut self, name: &str, given: &Map<String, J>) -> Result<Built, String> {
        let views = self.views;
        let def = views.get(name).ok_or_else(|| "no such view (not sent by the host)".to_string())?;
        if self.stack.len() >= self.ev.limits.depth {
            return Err(format!("views nested deeper than {}", self.ev.limits.depth));
        }
        for k in given.keys() {
            if !def.props.contains(k) {
                return Err(format!("no prop `{k}`"));
            }
        }
        let mut locals = Vec::new();
        for p in &def.props {
            let e = given.get(p).ok_or_else(|| format!("missing prop `{p}`"))?;
            locals.push((p.clone(), self.ev.eval(e)?));
        }
        let outer = std::mem::replace(&mut self.ev.locals, locals);
        let outer_nest = std::mem::replace(&mut self.nest, 0);
        self.stack.push(name.to_string());
        self.path.push(name.to_string());
        let built = self.node(&def.body);
        self.path.pop();
        self.stack.pop();
        self.nest = outer_nest;
        self.ev.locals = outer;
        let mut inner = built?;
        if let Some(e) = self.frame_errors.get(name) {
            let line = format!("dev: {name}: {e}");
            inner = Built::Box(self.plain(Kind::Col), vec![Built::Strip(line), inner]);
        }
        Ok(inner)
    }

    fn plain(&self, kind: Kind) -> Spec {
        Spec { kind, flags: Vec::new(), style: Vec::new(), hover: Vec::new(), hover_flags: Vec::new(), click: None, width: None, transition: None, id: self.here(), view: self.cur_view(), list: None }
    }

    fn cur_view(&self) -> String {
        self.stack.last().cloned().unwrap_or_default()
    }

    fn action(&mut self, a: &J) -> Result<(String, Vec<Val>), String> {
        let name = a.get("action").and_then(J::as_str).ok_or("an action needs a name")?.to_string();
        let mut args = Vec::new();
        for x in a.get("args").and_then(J::as_array).map(Vec::as_slice).unwrap_or(&[]) {
            args.push(self.ev.eval(x)?);
        }
        Ok((name, args))
    }

    fn styles(&mut self, map: &Map<String, J>) -> Result<Vec<Sty>, String> {
        let mut out = Vec::new();
        for (k, v) in map {
            let val = self.ev.eval(v).map_err(|e| format!("style `{k}`: {e}"))?;
            out.push(Sty { key: k.clone(), val });
        }
        Ok(out)
    }

    fn flag_names(n: &Map<String, J>) -> Vec<String> {
        match n.get("flags").and_then(J::as_array) {
            Some(a) => a.iter().filter_map(|f| f.as_str().map(String::from)).collect(),
            None => Vec::new(),
        }
    }

    fn spec(&mut self, n: &Map<String, J>, kind: Kind, with_click: bool) -> Result<Spec, String> {
        let flags = Self::flag_names(n);
        let mut style = Vec::new();
        let mut hover = Vec::new();
        let mut hover_flags = Vec::new();
        if let Some(s) = n.get("style").and_then(J::as_object) {
            style = self.styles(s)?;
        }
        if let Some(h) = n.get("hover").and_then(J::as_object) {
            hover_flags = Self::flag_names(h);
            if let Some(s) = h.get("style").and_then(J::as_object) {
                hover = self.styles(s)?;
            }
        }
        let click = match n.get("on").and_then(|o| o.get("click")) {
            Some(a) if with_click => Some(self.action(a)?),
            _ => None,
        };
        let width = match n.get("on").and_then(|o| o.get("width")) {
            Some(a) => Some(self.action(a)?),
            None => None,
        };
        let transition = match n.get("transition") {
            Some(t) => {
                let ms = t.get("ms").and_then(J::as_u64).ok_or("`transition` needs `ms`")?;
                Some((ms, t.get("ease").and_then(J::as_str).unwrap_or("ease_out").to_string()))
            }
            None => None,
        };
        Ok(Spec { kind, flags, style, hover, hover_flags, click, width, transition, id: self.here(), view: self.cur_view(), list: None })
    }

    fn nodes(&mut self, list: Option<&Vec<J>>) -> Result<Vec<Built>, String> {
        if self.nest >= self.ev.limits.depth {
            return Err(format!("elements nested deeper than {}", self.ev.limits.depth));
        }
        self.nest += 1;
        let r = self.nodes_in(list);
        self.nest -= 1;
        r
    }

    fn nodes_in(&mut self, list: Option<&Vec<J>>) -> Result<Vec<Built>, String> {
        let mut out = Vec::new();
        for (i, n) in list.map(Vec::as_slice).unwrap_or(&[]).iter().enumerate() {
            self.path.push(i.to_string());
            let r = self.node_into(n, &mut out);
            self.path.pop();
            r?;
        }
        Ok(out)
    }

    /// One element, or a single node as a view's whole body.
    fn node(&mut self, n: &J) -> Result<Built, String> {
        let mut out = Vec::new();
        self.path.push("0".into());
        let r = self.node_into(n, &mut out);
        self.path.pop();
        r?;
        match out.len() {
            1 => Ok(out.remove(0)),
            _ => Ok(Built::Box(self.plain(Kind::Col), out)),
        }
    }

    fn node_into(&mut self, n: &J, out: &mut Vec<Built>) -> Result<(), String> {
        self.ev.step()?;
        let m = n.as_object().ok_or("an element is an object")?;
        let el = m.get("el").and_then(J::as_str).ok_or("an element needs `el`")?;
        match el {
            "component" if self.is_icomp(m) => {
                let b = self.icomp(m)?;
                out.push(b);
            }
            _ if dev_comp::special(m, el) => {
                let b = self.cnode(m, el)?;
                out.push(b);
            }
            "column" | "row" | "div" => {
                let kind = match el {
                    "column" => Kind::Col,
                    "row" => Kind::Row,
                    _ => Kind::Div,
                };
                let spec = self.spec(m, kind, true)?;
                let kids = self.nodes(m.get("children").and_then(J::as_array))?;
                out.push(Built::Box(spec, kids));
            }
            "dialog" => {
                let spec = self.spec(m, Kind::Col, false)?;
                let close = self.action(m.get("on").and_then(|o| o.get("close")).ok_or("`dialog` needs an `on_close` action")?)?;
                let kids = self.nodes(m.get("children").and_then(J::as_array))?;
                out.push(Built::Dialog { spec, kids, close });
            }
            "text" => {
                let spec = self.spec(m, Kind::Div, true)?;
                let text = show(&self.ev.eval(m.get("value").ok_or("`text` needs a `value`")?)?)?;
                let marks = m.get("marks").and_then(J::as_array);
                let tokens = m.get("tokens");
                let click_char = match m.get("on").and_then(|o| o.get("click_char")) {
                    Some(a) => Some(self.action(a)?),
                    None => None,
                };
                let secondary_char = match m.get("on").and_then(|o| o.get("secondary_click_char")) {
                    Some(a) => Some(self.action(a)?),
                    None => None,
                };
                if marks.is_none() && tokens.is_none() && click_char.is_none() {
                    out.push(Built::Text(spec, text));
                } else {
                    let mut list = Vec::new();
                    for mark in marks.into_iter().flatten() {
                        let mut at: [Option<i64>; 4] = [None; 4];
                        for (i, k) in ["from", "count", "bg", "color"].into_iter().enumerate() {
                            if let Some(e) = mark.get(k) {
                                at[i] = Some(self.ev.eval(e)?.as_i64().map_err(|e| format!("marks: {k}: {e}"))?);
                            }
                        }
                        let under = match mark.get("underline") {
                            Some(e) => matches!(self.ev.eval(e)?, Val::B(true)),
                            None => false,
                        };
                        list.push((at[0].unwrap_or(0), at[1].unwrap_or(0), at[2], at[3], under));
                    }
                    let tokens = match tokens {
                        Some(e) => show(&self.ev.eval(e)?)?,
                        None => String::new(),
                    };
                    let mut colors = Vec::new();
                    for c in m.get("token_colors").and_then(J::as_array).into_iter().flatten() {
                        colors.push(if c.is_null() { None } else { Some(self.ev.eval(c)?.as_i64().map_err(|e| format!("token_colors: {e}"))?) });
                    }
                    out.push(Built::Marked(spec, text, list, tokens, colors, click_char, secondary_char));
                }
            }
            "image" => {
                let spec = self.spec(m, Kind::Div, false)?;
                let src = self.ev.eval(m.get("src").ok_or("`image` needs a `src`")?)?.as_str()?.to_string();
                out.push(Built::Image(spec, src));
            }
            "svg" => {
                let spec = self.spec(m, Kind::Div, false)?;
                let src = self.ev.eval(m.get("src").ok_or("`svg` needs a `src`")?)?.as_str()?.to_string();
                let rotate = match m.get("rotate") {
                    Some(r) => self.ev.eval(r)?.as_f64()?,
                    None => 0.0,
                };
                out.push(Built::Svg(spec, src, rotate));
            }
            "if" => {
                let yes = self.ev.eval(m.get("cond").ok_or("`if` needs a `cond`")?)?.as_bool()?;
                let branch = if yes { "then" } else { "else" };
                self.path.push(branch.into());
                let kids = self.nodes(m.get(branch).and_then(J::as_array));
                self.path.pop();
                out.extend(kids?);
            }
            "times" => {
                // `count.times do |i| ... end`: the body once for each i from 0 to count - 1.
                let count = self.ev.eval(m.get("count").ok_or("`times` needs a `count`")?)?.as_i64()?;
                let var = m.get("var").and_then(J::as_str).ok_or("`times` needs a `var`")?;
                let body = m.get("body").and_then(J::as_array);
                for i in 0..count.max(0) {
                    self.ev.step()?;
                    self.ev.locals.push((var.to_string(), Val::I(i)));
                    self.path.push(format!("times:{i}"));
                    let kids = self.nodes(body);
                    self.path.pop();
                    self.ev.locals.pop();
                    out.extend(kids?);
                }
            }
            "each" => {
                let list = m.get("list").and_then(J::as_str).ok_or("`each` needs a `list`")?;
                let var = m.get("var").and_then(J::as_str).ok_or("`each` needs a `var`")?;
                let body = m.get("body").and_then(J::as_array);
                let steps = m.get("steps").and_then(J::as_array).map(Vec::as_slice).unwrap_or(&[]);
                let mut rows = Vec::new();
                let keys = self.shown_keys(list, steps)?;
                let scroll_to = match m.get("scroll_to") {
                    Some(e) => {
                        let to = self.ev.eval(e)?;
                        keys.iter().position(|k| *k == to).map(|ix| (show(&to).unwrap_or_default(), ix))
                    }
                    None => None,
                };
                // `virtual: true` (the compiled app's uniform_list): only the rows near the view are built.
                let virt = m.get("virtual").and_then(J::as_bool).unwrap_or(false).then(|| {
                    let seen = self.scrolled.get(&self.here()).cloned().unwrap_or_default();
                    let window = self.ev.env.window("height").map_or(seen.height, |h| h as f32);
                    list_rows(keys.len(), &seen, scroll_to, window)
                });
                let near = virt.as_ref().map_or(0..keys.len(), |(near, _)| near.clone());
                for key in &keys[near] {
                    self.ev.step()?;
                    self.ev.locals.push((var.to_string(), key.clone()));
                    self.path.push(format!("{list}:{}", show(key).unwrap_or_default()));
                    let kids = self.nodes(body);
                    self.path.pop();
                    self.ev.locals.pop();
                    rows.extend(kids?);
                }
                if let Some((_, left_out)) = virt {
                    // The container's only child, filling it and scrolling. Its rows are taken to be of one height
                    // (the compiled app's have a literal one), one element each.
                    for r in &mut rows {
                        if let Built::Box(spec, _) | Built::Text(spec, _) | Built::Marked(spec, ..) = r {
                            spec.flags.push("flex_none".into());
                        }
                    }
                    let mut spec = self.plain(Kind::Col);
                    spec.flags.push("size_full".into());
                    spec.style.push(Sty { key: "scroll".into(), val: Val::S("y".into()) });
                    spec.list = Some(left_out);
                    out.push(Built::Box(spec, rows));
                } else {
                    out.extend(rows);
                }
            }
            "view" => {
                let name = m.get("name").and_then(J::as_str).ok_or("`view` needs a `name`")?;
                let props = m.get("props").and_then(J::as_object).cloned().unwrap_or_default();
                let b = self.view(name, &props);
                out.push(b);
            }
            "component" => {
                let name = m.get("name").and_then(J::as_str).ok_or("`component` needs a `name`")?;
                let spec = self.spec(m, Kind::Div, false)?;
                let mut props = Vec::new();
                for (k, e) in m.get("props").and_then(J::as_object).into_iter().flatten() {
                    props.push((k.clone(), self.ev.eval(e).map_err(|e| format!("`{name}`, prop `{k}`: {e}"))?));
                }
                let on_change = match m.get("on_change") {
                    Some(a) => Some(self.action(a)?),
                    None => None,
                };
                out.push(Built::Comp { spec, name: snake(name), props, on_change });
            }
            "tree" => {
                // The list's rows as (key, label, parent): Realize nests them into the items of gpui-component's Tree.
                let spec = self.spec(m, Kind::Div, false)?;
                let list = m.get("list").and_then(J::as_str).ok_or("`tree` needs a `list`")?;
                let mut nodes = Vec::new();
                for key in self.ev.env.keys(list) {
                    let label = self.ev.env.item(list, &key, "label").map(|v| show(&v)).ok_or_else(|| format!("tree: `{list}` has no `label`"))??;
                    let parent = self.ev.env.item(list, &key, "parent").map(|v| show(&v)).ok_or_else(|| format!("tree: `{list}` has no `parent`"))??;
                    nodes.push((show(&key)?, label, parent));
                }
                let on_pick = self.action(m.get("on_pick").ok_or("`tree` needs `on_pick`")?)?;
                out.push(Built::Tree { spec, nodes, on_pick });
            }
            "text_input" => {
                // The compiled app's field (TextInput), kept by DevRoot::inputs: typing edits it, Enter runs `on_submit`.
                let spec = self.spec(m, Kind::Div, false)?;
                let placeholder = m.get("placeholder").and_then(J::as_str).unwrap_or("").to_string();
                let bind = m.get("bind").and_then(J::as_str).map(String::from);
                let shown = match (m.get("value"), &bind) {
                    (Some(v), _) => Some(show(&self.ev.eval(v)?)?),
                    (None, Some(b)) => Some(show(&self.ev.env.state(b).ok_or_else(|| format!("text_input: no state `{b}`"))?)?),
                    (None, None) => None,
                };
                let on_submit = match m.get("on_submit") {
                    Some(a) => Some(self.action(a)?),
                    None => None,
                };
                out.push(Built::Input { spec, placeholder, bind, shown, on_submit });
            }

            _ => {
                // select: the bound field (or `value`) shows; a click opens the list of `options`, read only while it
                // is open.
                let spec = self.spec(m, Kind::Div, false)?;
                let bind = m.get("bind").and_then(J::as_str).map(String::from);
                let shown = match (m.get("value"), &bind) {
                    (Some(v), _) => show(&self.ev.eval(v).map_err(|e| format!("select value: {e}"))?)?,
                    (None, Some(b)) => match self.ev.env.state(b) {
                        Some(v) => show(&v)?,
                        None => return Err(format!("select: no state `{b}`")),
                    },
                    (None, None) => return Err("`select` needs a `bind` or a `value`".into()),
                };
                let on_change = match m.get("on_change") {
                    Some(a) => Some(self.action(a)?),
                    None => None,
                };
                let options = match m.get("options") {
                    Some(o) if self.open.contains(&spec.id) => select_options(&self.ev.eval(o).map_err(|e| format!("select options: {e}"))?)?,
                    _ => Vec::new(),
                };
                let menu = match m.get("menu").and_then(J::as_object) {
                    Some(mm) => {
                        let mfl = Self::flag_names(mm);
                        let mst = match mm.get("style").and_then(J::as_object) {
                            Some(s) => self.styles(s)?,
                            None => Vec::new(),
                        };
                        let ih = match mm.get("item_hover") {
                            Some(v) => Some(self.ev.eval(v).map_err(|e| format!("select item_hover: {e}"))?.as_i64().map_err(|e| format!("select item_hover: {e}"))? as u32),
                            None => None,
                        };
                        Some((mfl, mst, ih))
                    }
                    None => None,
                };
                out.push(Built::Select { spec, bind, shown, options, on_change, menu });
            }
        }
        Ok(())
    }
}

/// The strings of a `select`'s options (a binding's list of strings).
pub fn select_options(v: &Val) -> Result<Vec<String>, String> {
    let list = v.as_list().map_err(|e| format!("select options: {e}"))?;
    list.iter().map(|o| o.as_str().map(String::from).map_err(|e| format!("select options: {e}"))).collect()
}

/// A click on a container with `toggle:` or `set:` is the reserved action `__toggle` (field) or `__set` (field, value):
/// the field to set and its new value, `get` reading the current one. None for an ordinary action.
pub fn click_plan(name: &str, args: &[Val], get: &dyn Fn(&str) -> Option<Val>) -> Result<Option<(String, Val)>, String> {
    match (name, args) {
        ("__set", [field, v]) => Ok(Some((field.as_str()?.to_string(), v.clone()))),
        ("__toggle", [field]) => {
            let f = field.as_str()?;
            let cur = get(f).ok_or_else(|| format!("toggle: no field `{f}`"))?.as_bool().map_err(|e| format!("toggle: `{f}`: {e}"))?;
            Ok(Some((f.to_string(), Val::B(!cur))))
        }
        ("__set" | "__toggle", _) => Err(format!("`{name}` has the wrong number of arguments")),
        _ => Ok(None),
    }
}

/// What a click runs: `toggle:`/`set:` through `Store::dev_set`, anything else through `Store::dev_act`.
fn run_click(st: &mut Store, name: &str, args: &[Val], cx: &mut Context<Store>) -> Result<(), String> {
    let plan = click_plan(name, args, &|f| st.state.dev_get(f))?;
    match plan {
        Some((field, v)) => st.dev_set(&field, v, cx),
        None => st.dev_act(name, args, cx),
    }
}

fn order(a: &Val, b: &Val) -> Result<std::cmp::Ordering, String> {
    match (a, b) {
        (Val::I(x), Val::I(y)) => Ok(x.cmp(y)),
        (Val::F(x), Val::F(y)) => x.partial_cmp(y).ok_or_else(|| "sort_by: cannot order NaN".to_string()),
        (Val::S(x), Val::S(y)) => Ok(x.cmp(y)),
        (Val::B(x), Val::B(y)) => Ok(x.cmp(y)),
        _ => Err(format!("sort_by: cannot order {} and {}", a.kind(), b.kind())),
    }
}

impl Builder<'_> {
    /// The keys an `each` shows: the list's, through its `select`, `reject` and `sort_by` steps (each binds its `var` to a key).
    fn shown_keys(&mut self, list: &str, steps: &[J]) -> Result<Vec<Val>, String> {
        let mut keys = self.ev.env.keys(list);
        for step in steps {
            let op = step.get("op").and_then(J::as_str).unwrap_or("");
            let var = step.get("var").and_then(J::as_str).ok_or("a step needs a `var`")?;
            let body = step.get("body").ok_or("a step needs a `body`")?;
            let mut scored = Vec::new();
            for k in keys {
                self.ev.step()?;
                self.ev.locals.push((var.to_string(), k.clone()));
                let v = self.ev.eval(body);
                self.ev.locals.pop();
                scored.push((k, v?));
            }
            keys = match op {
                "select" | "reject" => {
                    let want = op == "select";
                    let mut kept = Vec::new();
                    for (k, v) in scored {
                        if v.as_bool()? == want {
                            kept.push(k);
                        }
                    }
                    kept
                }
                "sort_by" => {
                    let mut err = None;
                    scored.sort_by(|a, b| order(&a.1, &b.1).unwrap_or_else(|e| { err = Some(e); std::cmp::Ordering::Equal }));
                    if let Some(e) = err {
                        return Err(e);
                    }
                    scored.into_iter().map(|(k, _)| k).collect()
                }
                _ => return Err(format!("unknown step `{op}`")),
            };
        }
        Ok(keys)
    }
}

/// How many rows a virtual list builds while the height of a row is not known (its first frame).
const FIRST_ROWS: usize = 64;

/// The rows a virtual list of `total` builds, and its box's `List`. `window` is the window's height: the rows that fit
/// in it are built, whatever the list's own height was at the last frame, so a window made taller shows no gap.
fn list_rows(total: usize, seen: &Scrolled, scroll_to: Option<(String, usize)>, window: f32) -> (std::ops::Range<usize>, List) {
    if seen.row <= 0.0 {
        let n = total.min(FIRST_ROWS);
        return (0..n, List { above: 0.0, below: 0.0, jump: None, again: n < total });
    }
    let mut top = seen.top;
    let mut jump = None;
    if let Some((key, ix)) = scroll_to {
        if seen.key.as_ref() != Some(&key) {
            // As gpui's scroll_to_item: only as far as it takes to show the row.
            let (y0, y1) = (ix as f32 * seen.row, (ix + 1) as f32 * seen.row);
            if y0 < top {
                top = y0;
            } else if y1 > top + seen.height {
                top = y1 - seen.height;
            }
            jump = Some((key, top));
        }
    }
    // gpui pulls a list scrolled past its end back to it, so the rows at the end are built too.
    let end = (total as f32 * seen.row - window).max(0.0);
    let first = (top.min(end).max(0.0) / seen.row) as usize;
    let last = ((top.max(0.0) / seen.row) as usize + (window / seen.row).ceil() as usize + 1).min(total);
    (first..last, List { above: first as f32 * seen.row, below: (total - last) as f32 * seen.row, jump, again: false })
}

// ---- pass 2: styles and elements ----

/// `match $n { 0 => el.p_0(), ... }`: the style method for a value, or the error.
macro_rules! pick {
    ($el:ident, $n:expr, $err:expr; $($v:literal => $f:ident),+ $(,)?) => {
        match $n {
            $($v => $el.$f(),)+
            _ => return Err($err),
        }
    };
}

const FLAGS: &[&str] = &[
    "flex_1", "flex_grow", "flex_none", "w_full", "h_full", "size_full", "flex_wrap", "items_center", "items_start", "items_end",
    "justify_center", "justify_between", "justify_start", "justify_end", "overflow_hidden", "cursor_pointer", "border_1", "border_2",
    "shadow_sm", "shadow_md", "shadow_lg", "text_xs", "text_sm", "text_base", "text_lg", "text_xl", "text_2xl", "rounded_sm", "rounded_md",
    "rounded_lg", "rounded_full", "relative", "absolute", "occlude",
];
const BORDERS: &[&str] = &["border", "border_t", "border_b", "border_l", "border_r"];

fn flag<E: Styled>(el: E, f: &str) -> Result<E, String> {
    Ok(match f {
        "flex_1" => el.flex_1(),
        "flex_grow" => el.flex_grow(),
        "flex_none" => el.flex_none(),
        "w_full" => el.w_full(),
        "h_full" => el.h_full(),
        "size_full" => el.size_full(),
        "flex_wrap" => el.flex_wrap(),
        "items_center" => el.items_center(),
        "items_start" => el.items_start(),
        "items_end" => el.items_end(),
        "justify_center" => el.justify_center(),
        "justify_between" => el.justify_between(),
        "justify_start" => el.justify_start(),
        "justify_end" => el.justify_end(),
        "overflow_hidden" => el.overflow_hidden(),
        "cursor_pointer" => el.cursor_pointer(),
        "text_center" => el.text_center(),
        "border_1" => el.border_1(),
        "border_2" => el.border_2(),
        "shadow_sm" => el.shadow_sm(),
        "shadow_md" => el.shadow_md(),
        "shadow_lg" => el.shadow_lg(),
        "text_xs" => el.text_xs(),
        "text_sm" => el.text_sm(),
        "text_base" => el.text_base(),
        "text_lg" => el.text_lg(),
        "text_xl" => el.text_xl(),
        "text_2xl" => el.text_2xl(),
        "rounded_sm" => el.rounded_sm(),
        "rounded_md" => el.rounded_md(),
        "rounded_lg" => el.rounded_lg(),
        "rounded_full" => el.rounded_full(),
        "relative" => el.relative(),
        "absolute" => el.absolute(),
        "occlude" => el, // not a style: `finish` gives it to the box
        _ => return Err(format!("unknown style `:{f}`")),
    })
}

fn pixels(k: &str, v: &Val) -> Result<f32, String> {
    v.as_i64().map(|i| i as f32).map_err(|e| format!("{k}: {e} (a size in pixels)"))
}

/// A size as a fraction of the parent (`w: 0.7`, `w: @done.to_f / @total.to_f`).
fn relative_of<E: Styled>(el: E, k: &str, f: f32) -> Result<E, String> {
    let r = gpui::relative(f);
    Ok(match k {
        "w" => el.w(r),
        "h" => el.h(r),
        "size" => el.size(r),
        "min_w" => el.min_w(r),
        "min_h" => el.min_h(r),
        "max_w" => el.max_w(r),
        "max_h" => el.max_h(r),
        _ => return Err(format!("{k}: takes pixels or a whole number, not a fraction")),
    })
}

/// One style key, by the rules `ViewCompiler#styles` applies to the same key.
fn style_one<E: Styled>(mut el: E, s: &Sty, all: &[Sty]) -> Result<E, String> {
    let k = s.key.as_str();
    if matches!(s.val, Val::B(true)) && FLAGS.contains(&k) {
        return flag(el, k);
    }
    if BORDERS.contains(&k) {
        let w = match &s.val {
            Val::I(w) if (0..=8).contains(w) => *w,
            _ => return Err(format!("{k}: takes a width in pixels, 0 to 8")),
        };
        let e = || format!("{k}: takes a width in pixels, 0 to 8");
        return Ok(match k {
            "border" => pick!(el, w, e(); 0 => border_0, 1 => border_1, 2 => border_2, 3 => border_3, 4 => border_4, 5 => border_5, 6 => border_6, 7 => border_7, 8 => border_8),
            "border_t" => pick!(el, w, e(); 0 => border_t_0, 1 => border_t_1, 2 => border_t_2, 3 => border_t_3, 4 => border_t_4, 5 => border_t_5, 6 => border_t_6, 7 => border_t_7, 8 => border_t_8),
            "border_b" => pick!(el, w, e(); 0 => border_b_0, 1 => border_b_1, 2 => border_b_2, 3 => border_b_3, 4 => border_b_4, 5 => border_b_5, 6 => border_b_6, 7 => border_b_7, 8 => border_b_8),
            "border_l" => pick!(el, w, e(); 0 => border_l_0, 1 => border_l_1, 2 => border_l_2, 3 => border_l_3, 4 => border_l_4, 5 => border_l_5, 6 => border_l_6, 7 => border_l_7, 8 => border_l_8),
            _ => pick!(el, w, e(); 0 => border_r_0, 1 => border_r_1, 2 => border_r_2, 3 => border_r_3, 4 => border_r_4, 5 => border_r_5, 6 => border_r_6, 7 => border_r_7, 8 => border_r_8),
        });
    }
    if k == "weight" {
        return Ok(match &s.val {
            Val::S(w) if w == "normal" => el.font_weight(gpui::FontWeight::NORMAL),
            Val::S(w) if w == "medium" => el.font_weight(gpui::FontWeight::MEDIUM),
            Val::S(w) if w == "semibold" => el.font_weight(gpui::FontWeight::SEMIBOLD),
            Val::S(w) if w == "bold" => el.font_weight(gpui::FontWeight::BOLD),
            _ => return Err("weight: takes :normal, :medium, :semibold, :bold".into()),
        });
    }
    if k == "opacity" {
        let p = s.val.as_i64().map_err(|e| format!("opacity: {e} (a percentage, 0 to 100)"))?;
        return Ok(el.opacity((p as f32 / 100.0).clamp(0.0, 1.0)));
    }
    if k == "glow" {
        let c = s.val.as_i64().map_err(|e| format!("glow: {e} (a color as 0xRRGGBB)"))?;
        return Ok(el.shadow(vec![gpui::BoxShadow {
            color: rgb(c as u32).into(),
            offset: gpui::point(px(0.0), px(0.0)),
            blur_radius: px(8.0),
            spread_radius: px(0.0),
        }]));
    }
    if matches!(k, "bg" | "color" | "border_color") {
        let c = s.val.as_i64().map_err(|e| format!("{k}: {e} (a color as 0xRRGGBB)"))?;
        let alpha = match k {
            "bg" => all.iter().find(|x| x.key == "bg_alpha"),
            "border_color" => all.iter().find(|x| x.key == "border_alpha"),
            _ => None,
        };
        let mut col = rgb(c as u32);
        if let Some(a) = alpha {
            col.a = (a.val.as_i64().map_err(|e| format!("{}: {e}", a.key))? as f32 / 100.0).clamp(0.0, 1.0);
        }
        return Ok(match k {
            "bg" => el.bg(col),
            "color" => el.text_color(col),
            _ => el.border_color(col),
        });
    }
    if k == "font" {
        return Ok(el.font_family(s.val.as_str().map_err(|e| format!("font: {e}"))?.to_string()));
    }
    if k == "ligatures" {
        let on = s.val.as_bool().map_err(|e| format!("ligatures: {e}"))?;
        el.text_style().get_or_insert_default().font_features = Some(if on {
            gpui::FontFeatures::default()
        } else {
            gpui::FontFeatures(std::sync::Arc::new(vec![
                ("calt".to_string(), 0),
                ("liga".to_string(), 0),
                ("dlig".to_string(), 0),
            ]))
        });
        return Ok(el);
    }
    let is_dim = matches!(k, "w" | "h" | "size");
    let is_limit = matches!(k, "min_w" | "min_h" | "max_w" | "max_h");
    if let (true, Val::F(f)) = (is_dim || is_limit, &s.val) {
        return relative_of(el, k, *f as f32);
    }
    if is_limit || matches!(k, "top" | "left" | "right" | "bottom") {
        let p = px(pixels(k, &s.val)?);
        return Ok(match k {
            "min_w" => el.min_w(p),
            "min_h" => el.min_h(p),
            "max_w" => el.max_w(p),
            "max_h" => el.max_h(p),
            "top" => el.top(p),
            "left" => el.left(p),
            "right" => el.right(p),
            _ => el.bottom(p),
        });
    }
    if matches!(k, "p" | "px" | "py" | "pt" | "pb" | "pl" | "pr" | "m" | "mx" | "my" | "mt" | "mb" | "ml" | "mr" | "gap" | "w" | "h" | "size" | "rounded" | "text_size" | "line_height") {
        let p = px(pixels(k, &s.val)?);
        return Ok(match k {
            "p" => el.p(p),
            "px" => el.px(p),
            "py" => el.py(p),
            "pt" => el.pt(p),
            "pb" => el.pb(p),
            "pl" => el.pl(p),
            "pr" => el.pr(p),
            "m" => el.m(p),
            "mx" => el.mx(p),
            "my" => el.my(p),
            "mt" => el.mt(p),
            "mb" => el.mb(p),
            "ml" => el.ml(p),
            "mr" => el.mr(p),
            "gap" => el.gap(p),
            "w" => el.w(p),
            "h" => el.h(p),
            "size" => el.size(p),
            "rounded" => el.rounded(p),
            "line_height" => el.line_height(p),
            _ => el.text_size(p),
        });
    }
    Err(format!("unknown style `{k}:`"))
}

/// Flags, then styles. Keys that are behavior or other elements' business (scroll, hover, alpha companions) are not
/// styles of their own here.
pub fn apply_style<E: Styled>(mut el: E, flags: &[String], style: &[Sty]) -> Result<E, String> {
    for f in flags {
        el = flag(el, f)?;
    }
    for s in style {
        if matches!(s.key.as_str(), "scroll" | "tooltip" | "pulse" | "appear" | "transition" | "test_id" | "bg_alpha" | "border_alpha") {
            continue;
        }
        el = style_one(el, s, style)?;
    }
    Ok(el)
}

fn strip_el(msg: &str) -> AnyElement {
    div()
        .w_full()
        .px_2()
        .py_1()
        .bg(rgb(0xb91c1c))
        .text_color(rgb(0xffffff))
        .text_xs()
        .child(msg.to_string())
        .into_any_element()
}

/// Styles in `hover:` that reach text, which gpui sets at layout: an element with any tracks the mouse (`hovered`).
const HOVER_TEXT: &[&str] = &["color", "text_size", "weight", "font"];

/// Runs a press's action on the store; a failure shows as a strip (and in the dev log) until an action succeeds.
fn act(this: &mut DevRoot, name: &str, args: &[Val], cx: &mut Context<DevRoot>) {
    match this.store.update(cx, |st, cx| run_click(st, name, args, cx)) {
        Ok(()) => {
            if this.frame_errors.remove("action").is_some() {
                cx.notify();
            }
        }
        Err(e) => {
            let line = format!("action `{name}`: {e}");
            eprintln!("dev: {line}");
            this.frame_errors.insert("action".into(), line);
            cx.notify();
        }
    }
}

/// How many characters fit across `width`, each as wide as `0` in the text style in force (`on_width:`).
fn chars_across(width: gpui::Pixels, window: &mut Window) -> i64 {
    let style = window.text_style();
    let size = style.font_size.to_pixels(window.rem_size());
    let line = window.text_system().shape_line("0".repeat(100).into(), size, &[style.to_run(100)], None);
    let one = f32::from(line.width) / 100.0;
    if one > 0.0 {
        (f32::from(width) / one).floor() as i64
    } else {
        0
    }
}

/// Gives a styled box its children, and the behavior its spec asks for: a click runs the action, `scroll` scrolls,
/// `hover` styles apply while the mouse is over it. Those need an element id, as in the compiled app.
fn finish(d: Div, spec: &Spec, mut children: Vec<AnyElement>, cx: &mut Context<DevRoot>) -> Result<AnyElement, String> {
    let d = if spec.flags.iter().any(|f| f == "occlude") { d.occlude() } else { d };
    // `on_width:`: a canvas over the box measures it as it paints; the action runs with how many characters fit when
    // that is not the number the box told last (DevRoot::widths), as the compiled view's `width_child` does.
    let d = match spec.width.clone() {
        Some((name, args)) => {
            let (root, id) = (cx.entity(), spec.id.clone());
            let measure = gpui::canvas(
                |_, _, _| (),
                move |b: gpui::Bounds<gpui::Pixels>, _: (), window: &mut Window, cx: &mut App| {
                    let fit = chars_across(b.size.width, window);
                    cx.defer(move |cx| {
                        root.update(cx, |this, cx| {
                            if this.widths.insert(id, fit) != Some(fit) {
                                let mut args = args;
                                args.push(Val::I(fit));
                                act(this, &name, &args, cx);
                            }
                        });
                    });
                },
            );
            children.push(measure.absolute().size_full().into_any_element());
            d.relative()
        }
        None => d,
    };
    let scroll = spec.style.iter().find(|s| s.key == "scroll").map(|s| s.val.clone());
    let hovered = !spec.hover.is_empty() || !spec.hover_flags.is_empty();
    if spec.click.is_none() && scroll.is_none() && !hovered {
        return Ok(d.children(children).into_any_element());
    }
    apply_style(StyleRefinement::default(), &spec.hover_flags, &spec.hover)?;
    let mut s = d.id(ElementId::Name(spec.id.clone().into()));
    if let Some((name, args)) = spec.click.clone() {
        s = s.cursor_pointer().on_click(cx.listener(move |this: &mut DevRoot, _: &ClickEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
            act(this, &name, &args, cx);
        }));
    }
    match scroll {
        None => {}
        Some(Val::S(a)) if a == "y" => s = s.overflow_y_scroll(),
        Some(Val::S(a)) if a == "x" => s = s.overflow_x_scroll(),
        Some(_) => return Err("scroll: takes :y or :x".into()),
    }
    if hovered {
        let (flags, style) = (spec.hover_flags.clone(), spec.hover.clone());
        s = s.hover(move |st| apply_style(st, &flags, &style).unwrap_or_default());
    }
    if spec.hover.iter().any(|h| HOVER_TEXT.contains(&h.key.as_str())) {
        let id = spec.id.clone();
        s = s.on_hover(cx.listener(move |this: &mut DevRoot, h: &bool, _: &mut Window, cx: &mut Context<DevRoot>| {
            let changed = if *h { this.hovered.insert(id.clone()) } else { this.hovered.remove(&id) };
            if changed {
                cx.notify();
            }
        }));
        // `on_hover` hears only the mouse entering and leaving, so an element that appears under a resting mouse (a
        // reload, or a change that moves it in the tree) would keep its hover color without its hover text. A probe
        // over it asks gpui's hit test at every paint (a dialog on top still hides it) and corrects `hovered`.
        let (root, pid) = (cx.entity(), spec.id.clone());
        let probe = gpui::canvas(
            |bounds, window, _| window.insert_hitbox(bounds, gpui::HitboxBehavior::Normal),
            move |_, hitbox, window, cx| {
                let inside = hitbox.is_hovered(window);
                cx.defer(move |cx| {
                    root.update(cx, |this, cx| {
                        let changed = if inside { this.hovered.insert(pid.clone()) } else { this.hovered.remove(&pid) };
                        if changed {
                            cx.notify();
                        }
                    });
                });
            },
        );
        children.push(probe.absolute().size_full().into_any_element());
    }
    Ok(s.children(children).into_any_element())

}

/// `transition:` in the dev host. Each element that has one keeps, by its id (its place in the tree), the numbers its
/// color and pixel styles moved between and when the move began; a render whose target differs restarts from the
/// value shown at that moment, as the compiled `Tween` does, and the same easing functions apply. The window asks for
/// frames while any tween runs.
#[derive(Default)]
pub struct Tweens {
    live: HashMap<String, Anim>,
    used: HashSet<String>,
    running: bool,
}

struct Anim {
    /// Which styles move: (index in the spec's style, is a color). A color is three numbers (r, g, b), a size one.
    layout: Vec<(usize, bool)>,
    from: Vec<f32>,
    to: Vec<f32>,
    start: std::time::Instant,
}

const TWEEN_PX: &[&str] = &[
    "p", "px", "py", "pt", "pb", "pl", "pr", "m", "mx", "my", "mt", "mb", "ml", "mr", "gap", "w", "h", "size", "min_w", "min_h", "max_w", "max_h", "top",
    "left", "right", "bottom", "rounded", "text_size",
];

fn ease_fn(name: &str) -> fn(f32) -> f32 {
    match name {
        "linear" => Tween::linear,
        "ease_in" => Tween::ease_in,
        "ease_in_out" => Tween::ease_in_out,
        _ => Tween::ease_out,
    }
}

impl Tweens {
    fn begin(&mut self) {
        self.used.clear();
        self.running = false;
    }

    /// Forgets elements that were not rendered; true while some tween has not reached its target.
    fn end(&mut self) -> bool {
        let used = &self.used;
        self.live.retain(|k, _| used.contains(k));
        self.running
    }

    /// The spec's style with its colors and sizes at their in-between values (the style as is without `transition:`).
    fn style(&mut self, spec: &Spec, now: std::time::Instant) -> Vec<Sty> {
        let Some((ms, ease)) = &spec.transition else {
            return spec.style.clone();
        };
        let mut layout = Vec::new();
        let mut target = Vec::new();
        for (i, s) in spec.style.iter().enumerate() {
            let Val::I(v) = s.val else { continue };
            if matches!(s.key.as_str(), "bg" | "color" | "border_color") {
                layout.push((i, true));
                target.extend([(v >> 16 & 255) as f32, (v >> 8 & 255) as f32, (v & 255) as f32]);
            } else if TWEEN_PX.contains(&s.key.as_str()) || s.key == "opacity" {
                layout.push((i, false));
                target.push(v as f32);
            }
        }
        self.used.insert(spec.id.clone());
        let a = self.live.entry(spec.id.clone()).or_insert_with(|| Anim { layout: layout.clone(), from: target.clone(), to: target.clone(), start: now });
        let ease = ease_fn(ease);
        let progress = |a: &Anim| ((now - a.start).as_secs_f32() * 1000.0 / *ms as f32).min(1.0);
        if a.layout != layout {
            *a = Anim { layout: layout.clone(), from: target.clone(), to: target.clone(), start: now };
        } else if a.to != target {
            let e = ease(progress(&*a));
            a.from = a.from.iter().zip(&a.to).map(|(f, t)| f + (t - f) * e).collect();
            a.to = target;
            a.start = now;
        }
        let t = progress(&*a);
        if t < 1.0 {
            self.running = true;
        }
        let e = ease(t);
        // Not clamped: a size may be negative (`left: -40`), and a color channel stays in 0..255 because the easings
        // stay in 0..1.
        let at = |i: usize| (a.from[i] + (a.to[i] - a.from[i]) * e).round() as i64;
        let mut style = spec.style.clone();
        let mut n = 0;
        for (i, color) in &layout {
            style[*i].val = if *color {
                let c = (at(n).min(255) << 16) | (at(n + 1).min(255) << 8) | at(n + 2).min(255);
                n += 3;
                Val::I(c)
            } else {
                n += 1;
                Val::I(at(n - 1))
            };
        }
        style
    }
}

/// Pass 2: elements from the built tree. Components are made here and kept by `comps` across renders.
struct Realize<'a> {
    store: Entity<Store>,
    comps: &'a mut HashMap<String, DevComponent>,
    seen: HashSet<String>,
    dir: PathBuf,
    errors: Vec<String>,
    /// Element ids of the open `select`s.
    open: HashSet<String>,
    tweens: &'a mut Tweens,
    now: std::time::Instant,
    /// The window's content size, for a `dialog`'s dim layer.
    viewport: (gpui::Pixels, gpui::Pixels),
    /// Element ids the mouse is over (DevRoot::hovered).
    hovered: HashSet<String>,
    /// How many dialogs the element being realized is inside: a select's list there must not defer again (gpui panics).
    deferred: u32,
    /// The hovered ids drawn this render: the rest are dropped from DevRoot::hovered after it, since an element that goes
    /// away (CLOSE closing its dialog) never hears that the mouse left it, and would come back hovered.
    shown: HashSet<String>,
    select_at: &'a mut HashMap<String, std::rc::Rc<std::cell::Cell<[f32; 4]>>>,
    /// Open select lists inside a dialog, which the dialog draws after its own children (over them).
    lifted: Vec<AnyElement>,
    scrolls: &'a mut HashMap<String, (gpui::ScrollHandle, Option<String>)>,
    /// The text fields (DevRoot::inputs), and the window a `value:` field checks its focus in.
    inputs: &'a mut HashMap<String, Entity<TextInput>>,
    /// The trees (DevRoot::trees).
    trees: &'a mut HashMap<String, TreeKept>,
    window: &'a Window,
    /// The dialog that has the keys, as found this render (DevRoot::modal), and whether the element being realized is in it.
    modal: Option<Modal>,
    in_modal: bool,
    /// The id of the dialog that had the keys at the last render, and the place of its marked stop: a new dialog starts at 0.
    prev_modal: Option<String>,
    mark: usize,
    /// A virtual list left rows out before it knew the height of a row: one more frame is asked for.
    again: bool,
}

/// A dialog that has the keys: its element id, its `on_close` action, and the actions of its stops in the order drawn.
type Modal = (String, (String, Vec<Val>), Vec<(String, Vec<Val>)>);

/// The mark on the stop of a dialog that Return presses: a ring over it.
fn mark_ring() -> AnyElement {
    div().absolute().top_0().left_0().size_full().border_2().border_color(gpui::hsla(0.6, 0.9, 0.7, 1.0)).into_any_element()
}

impl Realize<'_> {
    /// While the mouse is over an element whose `hover:` has text styles, those join its own styles, so the text inside
    /// is laid out with them (as view_compiler.rb's `hov_N`): gpui's paint-time hover does not reach text.
    fn hover_style(&mut self, spec: &Spec, mut style: Vec<Sty>) -> Vec<Sty> {
        if self.hovered.contains(&spec.id) {
            self.shown.insert(spec.id.clone());
            style.extend(spec.hover.iter().cloned());
        }
        style
    }

    fn fail(&mut self, view: &str, e: String) -> AnyElement {
        let line = format!("dev: {view}: {e}");
        self.errors.push(line.clone());
        strip_el(&line)
    }

    /// Inside the dialog that has the keys, an element with a click is a stop of Tab, in the order drawn: whether it
    /// is the marked one, which Return presses.
    fn stop(&mut self, spec: &Spec) -> bool {
        let mark = self.mark;
        match (&spec.click, self.in_modal, self.modal.as_mut()) {
            (Some(click), true, Some((_, _, stops))) => {
                stops.push(click.clone());
                stops.len() - 1 == mark
            }
            _ => false,
        }
    }

    fn done(&mut self, spec: &Spec, r: Result<AnyElement, String>) -> AnyElement {
        match r {
            Ok(e) => e,
            Err(e) => self.fail(&spec.view, e),
        }
    }

    fn element(&mut self, b: &Built, cx: &mut Context<DevRoot>) -> AnyElement {
        match b {
            Built::Strip(line) => strip_el(line),
            Built::Box(spec, kids) => {
                let marked = self.stop(spec);
                let mut children: Vec<AnyElement> = kids.iter().map(|k| self.element(k, cx)).collect();
                if marked {
                    children.push(mark_ring());
                }
                let d = match spec.kind {
                    Kind::Col => div().flex().flex_col(),
                    Kind::Row => div().flex().flex_row(),
                    Kind::Div => div(),
                };
                let style = self.tweens.style(spec, self.now);
                let style = self.hover_style(spec, style);
                if let Some(list) = &spec.list {
                    // A virtual list: an empty box stands for the rows left out above and another for those below, so
                    // child 1 is the first built row (DevRoot::render reads the height of a row from it). It jumps
                    // to a new `scroll_to:` row (as the compiled app).
                    self.again |= list.again;
                    children.insert(0, div().flex_none().h(px(list.above)).into_any_element());
                    children.push(div().flex_none().h(px(list.below)).into_any_element());
                    let (handle, last) = self.scrolls.entry(spec.id.clone()).or_insert_with(|| (gpui::ScrollHandle::new(), None));
                    if let Some((key, top)) = &list.jump {
                        handle.set_offset(gpui::point(handle.offset().x, px(-*top)));
                        *last = Some(key.clone());
                    }
                    let handle = handle.clone();
                    let id = ElementId::Name(spec.id.clone().into());
                    let r = apply_style(d, &spec.flags, &style)
                        .map(|d| d.id(id).overflow_y_scroll().track_scroll(&handle).children(children).into_any_element());
                    return self.done(spec, r);
                }
                let r = apply_style(d, &spec.flags, &style).and_then(|d| finish(if marked { d.relative() } else { d }, spec, children, cx));
                self.done(spec, r)
            }
            Built::Text(spec, text) => {
                let marked = self.stop(spec);
                let mut children = vec![text.clone().into_any_element()];
                if marked {
                    children.push(mark_ring());
                }
                let style = self.tweens.style(spec, self.now);
                let style = self.hover_style(spec, style);
                let r = apply_style(div(), &spec.flags, &style).and_then(|d| finish(if marked { d.relative() } else { d }, spec, children, cx));
                self.done(spec, r)
            }
            Built::Marked(spec, text, marks, tokens, colors, click_char, secondary_char) => {
                let marked = self.stop(spec);
                let runs = text_marks(text, marks, tokens, colors);
                let styled = gpui::StyledText::new(text.clone()).with_highlights(runs);
                // gpui's layout of the text says which character is under the mouse (past the end: the last index).
                let layout = styled.layout().clone();
                let mut children = vec![styled.into_any_element()];
                if marked {
                    children.push(mark_ring());
                }
                let style = self.tweens.style(spec, self.now);
                let style = self.hover_style(spec, style);
                let pressed = |d: Div, cx: &mut Context<DevRoot>| match click_char.clone() {
                    Some((name, args)) => {
                        let text = text.clone();
                        let secondary = secondary_char.clone();
                        d.on_mouse_down(
                            gpui::MouseButton::Left,
                            cx.listener(move |this: &mut DevRoot, e: &MouseDownEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                                let i = match layout.index_for_position(e.position) {
                                    Ok(i) | Err(i) => i,
                                };
                                // With the secondary key held, the `on_secondary_click_char:` action runs in place of the other.
                                let (name, mut args) = match &secondary {
                                    Some((n, a)) if e.modifiers.secondary() => (n.clone(), a.clone()),
                                    _ => (name.clone(), args.clone()),
                                };
                                args.push(Val::I(text.get(..i).map_or(0, |t| t.chars().count()) as i64));
                                act(this, &name, &args, cx);
                            }),
                        )
                    }
                    None => d,
                };
                let r = apply_style(div(), &spec.flags, &style).and_then(|d| finish(pressed(if marked { d.relative() } else { d }, cx), spec, children, cx));
                self.done(spec, r)
            }
            Built::Dialog { spec, kids, close } => {
                // As view_compiler.rb's `dialog`: a window-sized dim layer over everything (deferred, priority 3),
                // its box centered; a press on the dim runs `on_close`, a press in the box stays in the box.
                // The first dialog drawn has the keys (DevRoot::modal): the elements in it with a click are its stops.
                let top = self.modal.is_none();
                if top {
                    if self.prev_modal.as_deref() != Some(spec.id.as_str()) {
                        self.mark = 0;
                    }
                    self.modal = Some((spec.id.clone(), close.clone(), Vec::new()));
                    self.in_modal = true;
                }
                self.deferred += 1;
                let children: Vec<AnyElement> = kids.iter().map(|k| self.element(k, cx)).collect();
                self.deferred -= 1;
                if top {
                    self.in_modal = false;
                }
                let lifted = std::mem::take(&mut self.lifted);
                let (name, args) = close.clone();
                let (w, h) = self.viewport;
                let r = apply_style(div().flex().flex_col(), &spec.flags, &spec.style).map(|b| {
                    let b = b
                        .id(ElementId::Name(format!("{}-box", spec.id).into()))
                        .on_mouse_down(gpui::MouseButton::Left, |_: &MouseDownEvent, _: &mut Window, cx: &mut App| cx.stop_propagation())
                        .children(children);
                    let dim = div()
                        .id(ElementId::Name(spec.id.clone().into()))
                        .occlude()
                        .w(w)
                        .h(h)
                        .flex()
                        .items_center()
                        .justify_center()
                        .bg(gpui::hsla(0.0, 0.0, 0.0, 0.55))
                        .on_mouse_down(
                            gpui::MouseButton::Left,
                            cx.listener(move |this: &mut DevRoot, _: &MouseDownEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                                act(this, &name, &args, cx);
                            }),
                        )
                        .child(b)
                        .children(lifted);
                    deferred(anchored().position_mode(gpui::AnchoredPositionMode::Window).position(gpui::point(px(0.0), px(0.0))).child(dim))
                        .with_priority(3)
                        .into_any_element()
                });
                self.done(spec, r)
            }
            Built::Image(spec, src) => {
                let r = apply_style(img(self.dir.join(src)), &spec.flags, &spec.style).map(|i| i.into_any_element());
                self.done(spec, r)
            }
            Built::Svg(spec, src, rotate) => {
                let s = gpui::svg()
                    .path(self.dir.join(src).to_string_lossy().into_owned())
                    .with_transformation(gpui::Transformation::rotate(gpui::radians((*rotate as f32).to_radians())));
                let r = apply_style(s, &spec.flags, &spec.style).map(|i| i.into_any_element());
                self.done(spec, r)
            }
            Built::Stub { spec, shown, arrow } => {
                let mut kids = vec![shown.clone().into_any_element()];
                if *arrow {
                    kids.push("▾".into_any_element());
                }
                let r = apply_style(div().flex().items_center().justify_between().gap_2().opacity(0.6), &spec.flags, &spec.style)
                    .and_then(|d| finish(d, spec, kids, cx));
                self.done(spec, r)
            }
            Built::Tree { spec, nodes, on_pick } => {
                // One tree per place, made once and kept: which nodes are open lives in its items.
                let key = format!("tree@{}", spec.id);
                self.seen.insert(key.clone());
                let kept = self.trees.entry(key).or_insert_with(|| (cx.new(|cx| TreeState::new(cx)), Vec::new(), Vec::new()));
                if kept.1 != *nodes {
                    // The list changed: its nodes again, those that were open still open. The tree forgets which
                    // node was picked (`set_items`).
                    let mut open = HashSet::new();
                    open_ids(&kept.2, &mut open);
                    let items = tree_items(nodes, "", &open, 0);
                    let given = items.clone();
                    kept.0.update(cx, |t, cx| t.set_items(given, cx));
                    kept.1 = nodes.clone();
                    kept.2 = items;
                }
                let state = kept.0.clone();
                let (store, act) = (self.store.clone(), on_pick.clone());
                // A row as the crate's ListItem: an arrow on a node that has nodes under it, the label (on one line,
                // cut off where the row ends), 16 px in for each level. The tree itself picks the row and opens or shuts it; the click here runs `on_pick`.
                let el = gpui_component::tree::tree(&state, move |ix, entry, selected, _, _| {
                    let (store, act) = (store.clone(), act.clone());
                    let id = entry.item().id.to_string();
                    let arrow = if !entry.is_folder() {
                        "  "
                    } else if entry.is_expanded() {
                        "▾ "
                    } else {
                        "▸ "
                    };
                    ListItem::new(ix)
                        .selected(selected)
                        .pl(px(8.0 + 16.0 * entry.depth() as f32))
                        .child(div().overflow_hidden().whitespace_nowrap().child(format!("{arrow}{}", entry.item().label)))
                        .on_click(move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                            let mut args = act.1.clone();
                            args.push(Val::S(id.clone()));
                            if let Err(e) = store.update(cx, |st, cx| st.dev_act(&act.0, &args, cx)) {
                                eprintln!("dev: tree: {e}");
                            }
                        })
                });
                let style = self.hover_style(spec, spec.style.clone());
                let r = apply_style(div(), &spec.flags, &style).and_then(|d| finish(d, spec, vec![el.into_any_element()], cx));
                self.done(spec, r)
            }
            Built::Input { spec, placeholder, bind, shown, on_submit } => {
                // One field per place, placeholder and action, made once and kept (its text and caret live in it).
                let key = format!("input@{}|{placeholder}|{bind:?}|{on_submit:?}", spec.id);
                self.seen.insert(key.clone());
                let input = match self.inputs.get(&key) {
                    Some(i) => i.clone(),
                    None => {
                        let (store, edit, act, clear) = (self.store.clone(), self.store.clone(), on_submit.clone(), bind.clone());
                        // As the compiled app: a bound field is emptied first, then the action runs with the text.
                        let submit: text_input::OnSubmit = Box::new(move |text: String, _: &mut Window, cx: &mut App| {
                            let r = store.update(cx, |st, cx| {
                                if let Some(b) = &clear {
                                    st.dev_set(b, Val::S(String::new()), cx)?;
                                }
                                if let Some((a, extra)) = &act {
                                    let mut args = extra.clone();
                                    args.push(Val::S(text));
                                    st.dev_act(a, &args, cx)?;
                                }
                                Ok::<(), String>(())
                            });
                            if let Err(e) = r {
                                eprintln!("dev: text_input: {e}");
                            }
                        });
                        let field = bind.clone();
                        let controlled = shown.is_some() && bind.is_none();
                        let placeholder = placeholder.clone();
                        let i = cx.new(move |cx| {
                            let t = TextInput::new(&placeholder, submit, cx);
                            match field {
                                Some(b) => t.bound(Box::new(move |text: String, _: &mut Window, cx: &mut App| {
                                    if let Err(e) = edit.update(cx, |st, cx| st.dev_set(&b, Val::S(text), cx)) {
                                        eprintln!("dev: text_input `{b}`: {e}");
                                    }
                                })),
                                None if controlled => t.controlled(),
                                None => t,
                            }
                        });
                        self.inputs.insert(key.clone(), i.clone());
                        i
                    }
                };
                if let Some(text) = shown {
                    let window = self.window;
                    let bound = bind.is_some();
                    input.update(cx, |t, _| if bound { t.sync(text) } else { t.sync_idle(text, window) });
                }
                let style = self.hover_style(spec, spec.style.clone());
                // The box centers the line in its height and clips overflow inside its padding, as the compiled text_input does.
                let r = apply_style(div().flex().items_center().overflow_hidden(), &spec.flags, &style)
                    .and_then(|d| finish(d, spec, vec![div().flex_1().min_w_0().overflow_hidden().child(input).into_any_element()], cx));
                self.done(spec, r)
            }
            Built::Select { spec, bind, shown, options, on_change, menu } => {
                const WRAP_FLAGS: &[&str] = &["flex_1", "flex_grow", "flex_none", "w_full", "h_full", "size_full"];
                const WRAP_KEYS: &[&str] = &["w", "min_w", "max_w", "m", "mx", "my", "mt", "mr", "mb", "ml"];
                let (wrap_flags, trig_flags): (Vec<String>, Vec<String>) =
                    spec.flags.iter().cloned().partition(|f| WRAP_FLAGS.contains(&f.as_str()));
                let (wrap_style, trig_style): (Vec<Sty>, Vec<Sty>) =
                    spec.style.iter().cloned().partition(|s| WRAP_KEYS.contains(&s.key.as_str()));
                let id = spec.id.clone();
                let is_open = self.open.contains(&id);
                let opener = id.clone();
                let at = self.select_at.entry(id.clone()).or_default().clone();
                let measure = at.clone();
                let measure = gpui::canvas(
                    move |b: gpui::Bounds<gpui::Pixels>, _, _| {
                        measure.set([f32::from(b.origin.x), f32::from(b.origin.y), f32::from(b.size.width), f32::from(b.size.height)])
                    },
                    |_, _, _, _| {},
                )
                .absolute()
                .left_0()
                .top_0()
                .size_full();
                let trigger = apply_style(
                    div().id(ElementId::Name(format!("{id}/sel").into())).w_full().flex().items_center().justify_between().gap_2().cursor_pointer(),
                    &trig_flags,
                    &trig_style,
                )
                .map(|d| {
                    d.relative()
                        .child(measure)
                        .child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().child(shown.clone()))
                        .child(div().flex_none().child("▾"))
                        .on_click(cx.listener(move |this: &mut DevRoot, _: &ClickEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                            let was = this.open.contains(&opener);
                            this.open.clear();
                            if !was {
                                this.open.insert(opener.clone());
                            }
                            cx.notify();
                        }))
                });
                let trigger = match trigger {
                    Ok(t) => t,
                    Err(e) => return self.fail(&spec.view, e),
                };
                let mut wrap_base = div().flex().flex_col();
                if wrap_flags.iter().any(|f| f == "flex_1") && !wrap_style.iter().any(|s| s.key == "min_w") {
                    wrap_base = wrap_base.min_w_0();
                }
                let mut wrap = match apply_style(wrap_base, &wrap_flags, &wrap_style) {
                    Ok(w) => w.child(trigger),
                    Err(e) => return self.fail(&spec.view, e),
                };
                if is_open {
                    let hover_bg = menu.as_ref().and_then(|(_, _, ih)| *ih).unwrap_or(0x27272a);
                    let rows: Vec<AnyElement> = options
                        .iter()
                        .enumerate()
                        .map(|(ix, name)| {
                            let (closer, bind, pick, on_change) = (id.clone(), bind.clone(), name.clone(), on_change.clone());
                            div()
                                .id(ElementId::Name(format!("{id}/opt{ix}").into()))
                                .w_full()
                                .h(px(32.0))
                                .flex()
                                .items_center()
                                .px_2()
                                .overflow_hidden()
                                .whitespace_nowrap()
                                .cursor_pointer()
                                .hover(move |s| s.bg(rgb(hover_bg)))
                                .child(name.clone())
                                .on_click(cx.listener(move |this: &mut DevRoot, _: &ClickEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                                    this.open.remove(&closer);
                                    this.pick(bind.as_deref(), &pick, on_change.as_ref(), cx);
                                }))
                                .into_any_element()
                        })
                        .collect();
                    let closer = id.clone();
                    let out_at = at.clone();
                    let popup_w = at.get()[2].max(220.0);
                    let popup_base = div()
                        .occlude()
                        .w(px(popup_w))
                        .flex()
                        .flex_col()
                        .p_1()
                        .shadow_lg()
                        .on_mouse_down(gpui::MouseButton::Left, |_: &MouseDownEvent, _: &mut Window, cx: &mut App| cx.stop_propagation());
                    let popup_styled = match menu {
                        Some((mfl, mst, _)) => {
                            let base = if mst.iter().any(|s| s.key == "border") { popup_base } else { popup_base.border_1() };
                            match apply_style(base, mfl, mst) {
                                Ok(p) => p,
                                Err(e) => return self.fail(&spec.view, e),
                            }
                        }
                        None => popup_base.border_1().bg(rgb(0x18181b)).text_color(rgb(0xe5e5e5)).border_color(rgb(0x3f3f46)).rounded_md(),
                    };
                    let popup = popup_styled
                        .on_mouse_down_out(cx.listener(move |this: &mut DevRoot, ev: &MouseDownEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                            let [x, y, w, h] = out_at.get();
                            let (px_x, px_y) = (f32::from(ev.position.x), f32::from(ev.position.y));
                            if px_x >= x && px_x <= x + w && px_y >= y && px_y <= y + h {
                                return;
                            }
                            this.open.remove(&closer);
                            cx.notify();
                        }))
                        .child(div().id(ElementId::Name(format!("{id}/list").into())).max_h(px(256.0)).overflow_y_scroll().children(rows));
                    let [x, y, _, h] = at.get();
                    let list = anchored()
                        .position_mode(gpui::AnchoredPositionMode::Window)
                        .position(gpui::point(px(x), px(y + h)))
                        .snap_to_window_with_margin(px(8.0))
                        .child(popup);
                    if self.deferred > 0 {
                        // In a dialog (already deferred; deferring again panics): the dialog's backdrop draws it above the box.
                        self.lifted.push(list.into_any_element());
                    } else {
                        wrap = wrap.child(deferred(list));
                    }
                }
                wrap.into_any_element()
            }
            Built::IComp { .. } | Built::Cbox { .. } | Built::Paint { .. } => self.ielement(b, cx),
            Built::Comp { spec, name, props, on_change } => {
                let key = format!("{name}@{}|{on_change:?}", spec.id);
                self.seen.insert(key.clone());
                let on = on_change.as_ref().map(|(a, v)| (a.as_str(), v.as_slice()));
                let made = match self.comps.get(&key) {
                    Some(c) => c.sync(props, cx),
                    None => dev_component(name, &self.store, props, on, cx).map(|c| {
                        self.comps.insert(key.clone(), c);
                    }),
                };
                if let Err(e) = made {
                    return self.fail(&spec.view, e);
                }
                let view = self.comps[&key].view.clone();
                let style = self.tweens.style(spec, self.now);
                let r = apply_style(div(), &spec.flags, &style).and_then(|d| finish(d, spec, vec![view.into_any_element()], cx));
                self.done(spec, r)
            }
        }
    }
}

thread_local! {
    /// Set when a render read `frame_ms`: the host then asks for the next frame, so a clock-drawn animation moves.
    static FRAME_READ: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// `frame_ms`: the wall clock in milliseconds, as the compiled app reads it.
pub fn frame_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// The state, by name, for the evaluator.
struct StateEnv<'a> {
    st: &'a State,
    w: i64,
    h: i64,
}

impl Env for StateEnv<'_> {
    fn state(&self, name: &str) -> Option<Val> {
        self.st.dev_get(name)
    }
    fn item(&self, list: &str, key: &Val, field: &str) -> Option<Val> {
        self.st.dev_item(list, key, field)
    }
    fn keys(&self, list: &str) -> Vec<Val> {
        self.st.dev_keys(list)
    }
    fn window(&self, axis: &str) -> Option<i64> {
        match axis {
            "width" => Some(self.w),
            "height" => Some(self.h),
            "frame" => {
                FRAME_READ.with(|f| f.set(true));
                Some(frame_ms())
            }
            _ => None,
        }
    }
    fn call(&self, name: &str, args: &[Val]) -> Result<Val, String> {
        dev_call(name, args)
    }
}

// ---- the window's view ----

/// What the window shows under `GPUI_DSL_DEV=1`: the root view the host named, interpreted.
pub struct DevRoot {
    store: Entity<Store>,
    views: HashMap<String, ViewDef>,
    root: Option<String>,
    /// The latest `actions` frame (name, label, keystroke, args): `key_down` finds a pressed key's action in it.
    actions: Vec<J>,
    /// The action of the app's `typed`, when it has one: `key_down` hands it the characters of a press no key took.
    typed: Option<String>,
    /// The app's `held`s: a modifier and the field `modifiers_changed` keeps true while it is down.
    held: Vec<(String, String)>,
    /// The window's focus, taken at the first render, so key presses reach `key_down`.
    focus: FocusHandle,
    focused: bool,
    /// The dialog showing, which has the keys (`key_down`), and the place of its marked stop.
    modal: Option<Modal>,
    mark: usize,
    /// The last frame error of each view (and `frame`, `action`): a strip, over the last good tree.
    frame_errors: BTreeMap<String, String>,
    comps: HashMap<String, DevComponent>,
    /// Element ids of the `select`s whose list is open, kept across renders.
    open: HashSet<String>,
    /// Element ids the mouse is over, of elements whose `hover:` has text styles (`HOVER_TEXT`).
    hovered: HashSet<String>,
    /// Each `select`'s box in the window (x, y, w, h), measured as it paints: where its list opens inside a dialog.
    select_at: HashMap<String, std::rc::Rc<std::cell::Cell<[f32; 4]>>>,
    /// How many characters each `on_width:` box told its action last, by element id.
    widths: HashMap<String, i64>,
    /// Each virtual list's scroll handle, by its box's element id, and the `scroll_to:` key it last jumped to.
    scrolls: HashMap<String, (gpui::ScrollHandle, Option<String>)>,
    /// Each `text_input`'s field, by place, placeholder and action (Realize's `input@` keys).
    inputs: HashMap<String, Entity<TextInput>>,
    /// Each `tree`, by place (Realize's `tree@` keys).
    trees: HashMap<String, TreeKept>,
    /// Render errors already printed, so a steady error prints once.
    reported: HashSet<String>,
    /// The state of each `transition:` element, across renders.
    tweens: Tweens,
    /// The interpreted components and their instances (dev_comp.rs).
    ihost: CompHost,
    dir: PathBuf,
    _subs: Vec<Subscription>,
}

impl DevRoot {
    pub fn new(store: Entity<Store>, cx: &mut Context<Self>) -> Self {
        // gpui-component's theme and keys, which its Tree (the `tree` element) draws with.
        gpui_component::init(cx);
        // stdin is read on its own thread (a read blocks); the frames reach the main thread through a channel that a
        // foreground task drains every 16 ms, the way the Store's `after` timers wait (`background_executor().timer`).
        let (tx, rx) = std::sync::mpsc::channel::<Vec<u8>>();
        std::thread::spawn(move || read_frames(std::io::stdin().lock(), |frame| tx.send(frame).is_ok()));
        cx.spawn(async move |this: WeakEntity<DevRoot>, cx: &mut AsyncApp| loop {
            cx.background_executor().timer(Duration::from_millis(16)).await;
            let mut got = Vec::new();
            while let Ok(frame) = rx.try_recv() {
                got.push(frame);
            }
            if got.is_empty() {
                continue;
            }
            let alive = this.update(cx, move |root, cx| {
                for frame in &got {
                    if !root.icomp_frame(frame) {
                        root.frame(frame, cx);
                    }
                }
                cx.notify();
            });
            if alive.is_err() {
                break;
            }
        })
        .detach();
        // Any store change re-renders the whole interpreted tree: the dev host has no per-field dependencies.
        let subs = vec![cx.subscribe(&store, |_: &mut DevRoot, _: Entity<Store>, _: &Changes, cx: &mut Context<DevRoot>| cx.notify())];
        DevRoot {
            store,
            views: HashMap::new(),
            root: None,
            actions: Vec::new(),
            typed: None,
            held: Vec::new(),
            frame_errors: BTreeMap::new(),
            comps: HashMap::new(),
            open: HashSet::new(),
            hovered: HashSet::new(),
            select_at: HashMap::new(),
            widths: HashMap::new(),
            scrolls: HashMap::new(),
            inputs: HashMap::new(),
            trees: HashMap::new(),
            reported: HashSet::new(),
            tweens: Tweens::default(),
            ihost: CompHost::default(),
            dir: PathBuf::from(DEV_APP_DIR),
            focus: cx.focus_handle(),
            focused: false,
            modal: None,
            mark: 0,
            _subs: subs,
        }
    }

    /// A picked option: the bound field (if any) is set, then the `on_change` action runs with the value appended to
    /// its arguments. A failure is a strip, as for any click.
    fn pick(&mut self, bind: Option<&str>, value: &str, on_change: Option<&(String, Vec<Val>)>, cx: &mut Context<Self>) {
        let r = self.store.update(cx, |st, cx| {
            if let Some(b) = bind {
                st.dev_set(b, Val::S(value.to_string()), cx)?;
            }
            if let Some((action, extra)) = on_change {
                let mut args = extra.clone();
                args.push(Val::S(value.to_string()));
                st.dev_act(action, &args, cx)?;
            }
            Ok::<(), String>(())
        });
        match r {
            Ok(()) => {
                if self.frame_errors.remove("action").is_some() {
                    cx.notify();
                }
            }
            Err(e) => {
                let line = format!("select `{}`: {e}", bind.unwrap_or("value"));
                eprintln!("dev: {line}");
                self.frame_errors.insert("action".into(), line);
                cx.notify();
            }
        }
        cx.notify();
    }

    /// A key press: runs the no-argument action whose `key` it is, as the compiled window's key bindings do. The
    /// frame names one keystroke an action, so of two `key`s for one action only the last works here. A press that
    /// is no action's key and carries printable characters, with neither cmd nor ctrl held, runs the `typed` action.
    fn key_down(&mut self, ev: &KeyDownEvent, window: &Window, cx: &mut Context<Self>) {
        // While a dialog shows it has the keys, and the app under it gets none: Escape closes it, Tab and Shift-Tab
        // move the mark through its stops, as the arrows do (Left and Up back, Right and Down on), Return and Space
        // press the marked one. With a text field of the dialog focused, only Escape is the dialog's.
        if let Some((_, close, stops)) = self.modal.clone() {
            let k = &ev.keystroke;
            let plain = !k.modifiers.platform && !k.modifiers.control && !k.modifiers.alt;
            let own = self.focus.is_focused(window);
            match k.key.as_str() {
                "escape" if plain => act(self, &close.0, &close.1, cx),
                "tab" | "left" | "right" | "up" | "down" if plain && own && !stops.is_empty() => {
                    let n = stops.len();
                    let back = matches!(k.key.as_str(), "left" | "up") || (k.key == "tab" && k.modifiers.shift);
                    self.mark = if back { (self.mark + n - 1) % n } else { (self.mark + 1) % n };
                    cx.notify();
                }
                "enter" | "space" if plain && own => {
                    if let Some((name, args)) = stops.get(self.mark) {
                        act(self, name, args, cx);
                    }
                }
                _ => {}
            }
            return;
        }
        let name = self.actions.iter().find_map(|a| {
            let stroke = Keystroke::parse(a.get("keystroke")?.as_str()?).ok()?;
            if ev.keystroke.modifiers == stroke.modifiers && ev.keystroke.key == stroke.key {
                a.get("name")?.as_str().map(str::to_string)
            } else {
                None
            }
        });
        if let Some(name) = name {
            act(self, &name, &[], cx);
        } else if let Some(name) = self.typed.clone() {
            let m = &ev.keystroke.modifiers;
            let typed = ev.keystroke.key_char.clone()
                .filter(|t| !m.platform && !m.control && !t.is_empty() && !t.chars().any(char::is_control));
            if let Some(text) = typed {
                act(self, &name, &[Val::S(text)], cx);
            }
        }
    }

    /// A modifier key went down or up: each `held` field says whether its modifier is down now, as the compiled
    /// window's `on_modifiers_changed` does.
    fn modifiers_changed(&mut self, ev: &gpui::ModifiersChangedEvent, cx: &mut Context<Self>) {
        let m = ev.modifiers;
        for (modifier, field) in self.held.clone() {
            let down = match modifier.as_str() {
                "ctrl" => m.control,
                "alt" => m.alt,
                "shift" => m.shift,
                "fn" => m.function,
                "secondary" => m.secondary(),
                _ => m.platform,
            };
            if let Err(e) = self.store.update(cx, |st, cx| st.dev_set(&field, Val::B(down), cx)) {
                eprintln!("dev: held: {e}");
            }
        }
    }

    /// Takes one frame. A bad one keeps the view's last good tree and shows its error in a strip.
    fn frame(&mut self, payload: &[u8], cx: &mut Context<Self>) {
        let started = std::time::Instant::now();
        match parse_frame(payload) {
            Ok(msg) => {
                self.frame_errors.remove("frame");
                match msg {
                    Msg::View { name, props, body } => {
                        self.frame_errors.remove(&name);
                        self.views.insert(name.clone(), ViewDef { props, body });
                        eprintln!("dev: frame {name} applied {:.2}ms", started.elapsed().as_secs_f64() * 1000.0);
                    }
                    Msg::Delete { name } => {
                        self.frame_errors.remove(&name);
                        self.views.remove(&name);
                    }
                    Msg::Root { name } => self.root = Some(name),
                    Msg::Token { name, value } => {
                        if let Err(e) = self.store.update(cx, |st, cx| st.dev_set(&name, value, cx)) {
                            eprintln!("dev: token: {e}");
                        }
                    }
                    Msg::Actions { actions, typed, held } => {
                        self.actions = actions;
                        self.typed = typed;
                        self.held = held;
                    }
                }
            }
            Err(e) => {
                eprintln!("dev: {}: {}", e.name, e.msg);
                self.frame_errors.insert(e.name, e.msg);
            }
        }
    }
}

/// Render timing for the dev log: the time `DevRoot::render` takes to build its element tree (not gpui's layout and
/// paint after it), printed every 5 s while rendering as `dev: render p50=.. p95=.. n=..` over the renders since the last line.
/// `gap` is the time from one render's start to the next's, counted only under 250 ms (back-to-back frames, as in a
/// transition): about 16.7 ms at 60 frames a second; more means layout and paint, or the frame requests, are behind.
#[derive(Default)]
struct RenderStats {
    ms: Vec<f64>,
    gaps: Vec<f64>,
    /// Time in `paint` areas (interpreted component drawing) since the last render, and per render.
    painting: f64,
    paints: Vec<f64>,
    /// From a render's start to the end of that frame's paint.
    frames: Vec<f64>,
    last: Option<std::time::Instant>,
    printed: Option<std::time::Instant>,
}

thread_local! {
    static RENDER_STATS: std::cell::RefCell<RenderStats> = std::cell::RefCell::new(RenderStats::default());
}

/// Ends a frame: the root's last child is painted.
fn note_frame(started: std::time::Instant) {
    let ms = started.elapsed().as_secs_f64() * 1000.0;
    RENDER_STATS.with(|stats| stats.borrow_mut().frames.push(ms));
}

/// Adds one `paint` area's drawing time to the frame's total (dev_comp's canvas).
pub(crate) fn note_paint(started: std::time::Instant) {
    let ms = started.elapsed().as_secs_f64() * 1000.0;
    RENDER_STATS.with(|stats| stats.borrow_mut().painting += ms);
}

fn note_render(started: std::time::Instant) {
    let now = std::time::Instant::now();
    RENDER_STATS.with(|stats| {
        let mut s = stats.borrow_mut();
        s.ms.push(now.duration_since(started).as_secs_f64() * 1000.0);
        if let Some(gap) = s.last.map(|l| started.duration_since(l).as_secs_f64() * 1000.0) {
            if gap < 250.0 {
                s.gaps.push(gap);
            }
        }
        s.last = Some(started);
        let painted = std::mem::take(&mut s.painting);
        s.paints.push(painted);
        let since = *s.printed.get_or_insert(now);
        if now.duration_since(since) >= Duration::from_secs(5) {
            let mut v = std::mem::take(&mut s.ms);
            v.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let at = |v: &[f64], q: f64| v[(((v.len() - 1) as f64) * q).round() as usize];
            let mut g = std::mem::take(&mut s.gaps);
            g.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let gaps = if g.is_empty() { String::new() } else { format!(" gap p50={:.1}ms p95={:.1}ms", at(&g, 0.5), at(&g, 0.95)) };
            let mut p = std::mem::take(&mut s.paints);
            p.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let mut f = std::mem::take(&mut s.frames);
            f.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let frames = if f.is_empty() { String::new() } else { format!(" frame p50={:.1}ms p95={:.1}ms", at(&f, 0.5), at(&f, 0.95)) };
            eprintln!("dev: render p50={:.2}ms p95={:.2}ms n={}{gaps} paint p50={:.1}ms p95={:.1}ms{frames}", at(&v, 0.5), at(&v, 0.95), v.len(), at(&p, 0.5), at(&p, 0.95));
            s.printed = Some(now);
        }
    });
}

impl Render for DevRoot {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let render_started = std::time::Instant::now();
        if !self.focused {
            self.focused = true;
            window.focus(&self.focus);
        }
        let size = window.viewport_size();
        let (w, h) = (f32::from(size.width) as i64, f32::from(size.height) as i64);
        let store = self.store.clone();
        let mut errors = Vec::new();
        let tree = match &self.root {
            None => None,
            Some(root) => {
                let env = StateEnv { st: &store.read(cx).state, w, h };
                let mut b = Builder::new(&env, &self.views, &self.frame_errors, Limits::default());
                b.open = self.open.clone();
                b.scrolled = self
                    .scrolls
                    .iter()
                    .map(|(id, (handle, key))| {
                        // Child 1 is the first built row (Realize, the list's box).
                        let row = handle.bounds_for_item(1).map_or(0.0, |r| f32::from(r.size.height));
                        (id.clone(), Scrolled { top: -f32::from(handle.offset().y), height: f32::from(handle.bounds().size.height), row, key: key.clone() })
                    })
                    .collect();
                self.ihost.begin();
                b.icomps = Some(&self.ihost);
                let t = b.root(root);
                errors = std::mem::take(&mut b.errors);
                Some(t)
            }
        };
        let mut kids: Vec<AnyElement> = Vec::new();
        for (name, e) in &self.frame_errors {
            if !self.views.contains_key(name) {
                kids.push(strip_el(&format!("dev: {name}: {e}")));
            }
        }
        self.tweens.begin();
        let now = std::time::Instant::now();
        let mut r = Realize { store, comps: &mut self.comps, seen: HashSet::new(), dir: self.dir.clone(), errors, open: self.open.clone(), tweens: &mut self.tweens, now, viewport: (size.width, size.height), hovered: self.hovered.clone(), deferred: 0, shown: HashSet::new(), select_at: &mut self.select_at, lifted: Vec::new(), scrolls: &mut self.scrolls, inputs: &mut self.inputs, trees: &mut self.trees, window: &*window, modal: None, in_modal: false, prev_modal: self.modal.as_ref().map(|m| m.0.clone()), mark: self.mark, again: false };
        kids.push(match &tree {
            Some(t) => r.element(t, cx),
            None => div().child("dev host: waiting for views").into_any_element(),
        });
        let Realize { seen, errors, shown, modal, mark, prev_modal, again, .. } = r;
        // A dialog that shows takes the keys from whatever had them (a text field under it).
        if modal.is_some() && modal.as_ref().map(|m| &m.0) != prev_modal.as_ref() {
            window.focus(&self.focus);
        }
        self.modal = modal;
        self.mark = mark;
        self.comps.retain(|k, _| seen.contains(k));
        self.inputs.retain(|k, _| seen.contains(k));
        self.trees.retain(|k, _| seen.contains(k));
        self.hovered.retain(|id| shown.contains(id));
        let ticking = FRAME_READ.with(|f| f.replace(false));
        if self.tweens.end() || ticking || again {
            window.request_animation_frame();
        }
        let now: HashSet<String> = errors.into_iter().collect();
        for line in &now {
            if !self.reported.contains(line) {
                eprintln!("{line}");
            }
        }
        self.reported = now;
        note_render(render_started);
        // Painted last: the time from this render's start to the end of the window's paint (build, layout, paint).
        kids.push(gpui::canvas(|_, _, _| (), move |_, _, _, _| note_frame(render_started)).absolute().size_full().into_any_element());
        div()
            .flex()
            .flex_col()
            .size_full()
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this: &mut DevRoot, ev: &KeyDownEvent, window: &mut Window, cx: &mut Context<DevRoot>| this.key_down(ev, window, cx)))
            .on_modifiers_changed(cx.listener(|this: &mut DevRoot, ev: &gpui::ModifiersChangedEvent, _: &mut Window, cx: &mut Context<DevRoot>| this.modifiers_changed(ev, cx)))
            .children(kids)
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    struct T;

    impl Env for T {
        fn state(&self, name: &str) -> Option<Val> {
            match name {
                "count" => Some(Val::I(7)),
                "name" => Some(Val::S("ab".into())),
                "ratio" => Some(Val::F(2.5)),
                _ => None,
            }
        }
        fn item(&self, list: &str, key: &Val, field: &str) -> Option<Val> {
            match (list, key, field) {
                ("threads", Val::I(k), "title") => Some(Val::S(format!("t{k}"))),
                ("threads", Val::I(k), "rank") => Some(Val::I(10 - k)),
                _ => None,
            }
        }
        fn keys(&self, list: &str) -> Vec<Val> {
            if list == "threads" { vec![Val::I(1), Val::I(2), Val::I(3)] } else { Vec::new() }
        }
        fn window(&self, axis: &str) -> Option<i64> {
            (axis == "width").then_some(800)
        }
        fn call(&self, name: &str, args: &[Val]) -> Result<Val, String> {
            match name {
                "Meris.double" => Ok(Val::I(args[0].as_i64()? * 2)),
                "Pedals.names" => Ok(Val::L(vec![Val::S("a".into()), Val::S("b".into())])),
                _ => Err(format!("no binding function `{name}`")),
            }
        }
    }

    fn ev(e: J) -> Result<Val, String> {
        Ev::new(&T, Limits::default()).eval(&e)
    }

    fn op(o: &str, a: J, b: J) -> J {
        json!({"op": o, "args": [a, b]})
    }

    fn i(n: i64) -> J {
        json!({"i": n})
    }

    #[test]
    fn splitter_cuts_frames_across_reads() {
        let mut s = FrameSplitter::default();
        assert!(s.push(b"noise\xF0{\"a\"").is_empty());
        let got = s.push(b":1}\xF7\xF0{}\xF7junk");
        assert_eq!(got, vec![b"{\"a\":1}".to_vec(), b"{}".to_vec()]);
    }

    #[test]
    fn splitter_restarts_on_a_second_start_and_ignores_a_stray_end() {
        let mut s = FrameSplitter::default();
        assert_eq!(s.push(b"\xF7\xF0abc\xF0def\xF7"), vec![b"def".to_vec()]);
    }

    #[test]
    fn read_frames_reads_to_the_end() {
        let mut got = Vec::new();
        read_frames(&b"\xF0x\xF7\xF0y\xF7"[..], |f| {
            got.push(f);
            true
        });
        assert_eq!(got, vec![b"x".to_vec(), b"y".to_vec()]);
    }

    #[test]
    fn frames_parse_and_bad_ones_name_their_view() {
        let ok = br#"{"k":"view","name":"A","props":["n"],"body":{"el":"text","value":{"s":"x"}}}"#;
        assert!(matches!(parse_frame(ok), Ok(Msg::View { ref name, ref props, .. }) if name == "A" && props == &["n"]));
        assert_eq!(parse_frame(br#"{"k":"delete","name":"A"}"#), Ok(Msg::Delete { name: "A".into() }));
        assert_eq!(parse_frame(br#"{"k":"root","name":"A"}"#), Ok(Msg::Root { name: "A".into() }));
        assert_eq!(parse_frame(br#"{"k":"token","name":"ink","value":255}"#), Ok(Msg::Token { name: "ink".into(), value: Val::I(255) }));
        assert_eq!(parse_frame(br#"{"k":"token","name":"mono","value":"Menlo"}"#), Ok(Msg::Token { name: "mono".into(), value: Val::S("Menlo".into()) }));
        assert_eq!(parse_frame(br#"{"k":"token","name":"ink"}"#).unwrap_err().name, "frame");
        let bad = parse_frame(br#"{"k":"view","name":"A","body":{"el":"blink"}}"#).unwrap_err();
        assert_eq!((bad.name.as_str(), bad.msg.as_str()), ("A", "unknown element `blink`"));
        assert_eq!(parse_frame(b"nope").unwrap_err().name, "frame");
        assert!(parse_frame(br#"{"k":"view","name":"A","body":{"el":"text","value":{"op":1}}}"#).is_err());
    }

    #[test]
    fn actions_frames_and_roles_parse() {
        let a = br#"{"k":"actions","actions":[{"name":"send","label":"Send","keystroke":null,"args":[]}]}"#;
        assert!(matches!(parse_frame(a), Ok(Msg::Actions { ref actions, typed: None, .. }) if actions.len() == 1));
        let t = br#"{"k":"actions","actions":[],"typed":"insert"}"#;
        assert!(matches!(parse_frame(t), Ok(Msg::Actions { typed: Some(ref name), .. }) if name == "insert"));
        assert!(parse_frame(br#"{"k":"actions"}"#).is_err());
        let good = br#"{"k":"view","name":"A","body":{"el":"text","value":{"s":"x"},"role":"button","label":{"s":"Go"}}}"#;
        assert!(parse_frame(good).is_ok());
        let bad = parse_frame(br#"{"k":"view","name":"A","body":{"el":"text","value":{"s":"x"},"role":"blink"}}"#).unwrap_err();
        assert_eq!(bad.name, "A");
        assert!(bad.msg.contains("unknown role `blink`"));
        assert!(parse_frame(br#"{"k":"view","name":"A","body":{"el":"text","value":{"s":"x"},"label":{"op":1}}}"#).is_err());
    }

    #[test]
    fn integers_are_checked_and_floor_divide() {
        assert_eq!(ev(op("/", i(-7), i(2))), Ok(Val::I(-4)));
        assert_eq!(ev(op("/", i(7), i(-2))), Ok(Val::I(-4)));
        assert_eq!(ev(op("%", i(-7), i(3))), Ok(Val::I(2)));
        assert_eq!(ev(op("%", i(7), i(-3))), Ok(Val::I(-2)));
        assert!(ev(op("/", i(1), i(0))).unwrap_err().contains("divided by 0"));
        assert!(ev(op("+", i(i64::MAX), i(1))).unwrap_err().contains("integer overflow"));
        assert!(ev(op("/", i(i64::MIN), i(-1))).unwrap_err().contains("integer overflow"));
        assert!(ev(json!({"op": "-", "args": [i(i64::MIN)]})).unwrap_err().contains("integer overflow"));
        assert_eq!(ev(json!({"op": "-", "args": [i(5)]})), Ok(Val::I(-5)));
    }

    #[test]
    fn types_must_match_and_logic_short_circuits() {
        assert!(ev(op("+", i(1), json!({"f": 1.0}))).unwrap_err().contains("same type"));
        assert_eq!(ev(op("+", json!({"s": "a"}), json!({"s": "b"}))), Ok(Val::S("ab".into())));
        assert_eq!(ev(op("<", json!({"s": "a"}), json!({"s": "b"}))), Ok(Val::B(true)));
        assert_eq!(ev(op("||", json!({"b": true}), i(1))), Ok(Val::B(true)));
        assert_eq!(ev(op("&&", json!({"b": false}), i(1))), Ok(Val::B(false)));
        assert!(ev(op("&&", json!({"b": true}), i(1))).is_err());
        assert_eq!(ev(json!({"op": "!", "args": [{"b": false}]})), Ok(Val::B(true)));
    }

    #[test]
    fn reads_ternary_interpolation_and_calls() {
        assert_eq!(ev(json!({"state": "count"})), Ok(Val::I(7)));
        assert!(ev(json!({"state": "nope"})).unwrap_err().contains("no state"));
        let t = json!({"cond": op(">", json!({"state": "count"}), i(5)), "then": {"s": "big"}, "else": {"s": "small"}});
        assert_eq!(ev(t), Ok(Val::S("big".into())));
        let s = json!({"interp": [{"s": "n="}, {"state": "count"}, {"s": " r="}, {"state": "ratio"}, {"s": " "}, {"b": true}]});
        assert_eq!(ev(s), Ok(Val::S("n=7 r=2.5 true".into())));
        assert_eq!(ev(json!({"item": "threads", "key": i(2), "field": "title"})), Ok(Val::S("t2".into())));
        assert_eq!(ev(json!({"window": "width"})), Ok(Val::I(800)));
        assert_eq!(ev(json!({"call": "Meris.double", "args": [i(4)]})), Ok(Val::I(8)));
    }

    #[test]
    fn methods_match_the_compiled_runtime() {
        let m = |name: &str, recv: J, args: Vec<J>| ev(json!({"method": name, "recv": recv, "args": args}));
        assert_eq!(m("upcase", json!({"state": "name"}), vec![]), Ok(Val::S("AB".into())));
        assert_eq!(m("to_s", i(255), vec![i(16)]), Ok(Val::S("ff".into())));
        assert_eq!(m("round", json!({"f": 2.456}), vec![i(1)]), Ok(Val::F(2.5)));
        assert_eq!(m("round", json!({"f": 2.5}), vec![]), Ok(Val::I(3)));
        assert_eq!(m("rjust", json!({"s": "7"}), vec![i(3), json!({"s": "0"})]), Ok(Val::S("007".into())));
        assert_eq!(m("clamp", i(9), vec![i(0), i(5)]), Ok(Val::I(5)));
        assert!(m("clamp", i(9), vec![i(5), i(0)]).is_err());
        assert_eq!(m("size", json!({"s": "héé"}), vec![]), Ok(Val::I(3)));
        assert_eq!(m("to_f", i(2), vec![]), Ok(Val::F(2.0)));
        assert_eq!(m("invert", J::Null, vec![i(0x000000)]), Ok(Val::I(0xffffff)));
        match m("contrast", J::Null, vec![i(0xffffff), i(0x000000)]) {
            Ok(Val::F(c)) => assert!((c - 21.0).abs() < 1e-6, "{c}"),
            other => panic!("{other:?}"),
        }
        assert!(m("frobnicate", i(1), vec![]).is_err());
    }

    #[test]
    fn a_list_state_has_size_empty_and_key() {
        let m = |name: &str, args: Vec<J>| ev(json!({"method": name, "recv": {"state": "threads"}, "args": args}));
        assert_eq!(m("size", vec![]), Ok(Val::I(3)));
        assert_eq!(m("empty?", vec![]), Ok(Val::B(false)));
        assert_eq!(m("key?", vec![i(2)]), Ok(Val::B(true)));
        assert_eq!(m("key?", vec![i(9)]), Ok(Val::B(false)));
    }

    #[test]
    fn a_transition_moves_colors_and_sizes_from_where_they_are() {
        let spec = |c: i64| Spec {
            kind: Kind::Div,
            flags: Vec::new(),
            style: vec![Sty { key: "bg".into(), val: Val::I(c) }, Sty { key: "w".into(), val: Val::I(c & 255) }],
            hover: Vec::new(),
            hover_flags: Vec::new(),
            click: None,
            width: None,
            transition: Some((100, "linear".into())),
            id: "a".into(),
            view: String::new(),
            list: None,
        };
        let at = |tw: &mut Tweens, c: i64, ms: u64, t0: std::time::Instant| {
            tw.begin();
            let s = tw.style(&spec(c), t0 + Duration::from_millis(ms));
            (s[0].val.clone(), s[1].val.clone(), tw.end())
        };
        let t0 = std::time::Instant::now();
        let mut tw = Tweens::default();
        assert_eq!(at(&mut tw, 0x000000, 0, t0), (Val::I(0), Val::I(0), false), "the first render starts at its target");
        assert_eq!(at(&mut tw, 0x646464, 0, t0), (Val::I(0), Val::I(0), true), "a new target starts from the value shown");
        assert_eq!(at(&mut tw, 0x646464, 50, t0), (Val::I(0x323232), Val::I(50), true));
        assert_eq!(at(&mut tw, 0x646464, 100, t0), (Val::I(0x646464), Val::I(100), false));
        let node = json!({"el": "div", "transition": {"ms": 0}});
        assert!(check_node(&node, 0).unwrap_err().contains("ms"));
        let node = json!({"el": "div", "transition": {"ms": 300, "ease": "ease_in_out"}});
        assert!(check_node(&node, 0).is_ok());
    }

    #[test]
    fn budgets_stop_runaway_work() {
        let mut e = Ev::new(&T, Limits { steps: 5, depth: 32 });
        let long = (0..10).fold(i(0), |acc, _| op("+", acc, i(1)));
        assert!(e.eval(&long).unwrap_err().contains("step budget"));
        let mut e = Ev::new(&T, Limits { steps: 1000, depth: 4 });
        assert!(e.eval(&long).unwrap_err().contains("nested deeper"));
    }

    fn build(views: &[(&str, &[&str], J)], root: &str) -> (Built, Vec<String>) {
        let table: HashMap<String, ViewDef> =
            views.iter().map(|(n, p, b)| (n.to_string(), ViewDef { props: p.iter().map(|s| s.to_string()).collect(), body: b.clone() })).collect();
        let fe = BTreeMap::new();
        let mut b = Builder::new(&T, &table, &fe, Limits::default());
        let t = b.root(root);
        (t, b.errors)
    }

    fn texts(b: &Built, out: &mut Vec<String>) {
        match b {
            Built::Text(_, t) => out.push(t.clone()),
            Built::Box(_, kids) => kids.iter().for_each(|k| texts(k, out)),
            Built::Strip(s) => out.push(s.clone()),
            _ => {}
        }
    }

    #[test]
    fn each_binds_the_key_filters_and_sorts() {
        let body = json!({"el": "column", "children": [{
            "el": "each", "list": "threads", "var": "t",
            "steps": [
                {"op": "reject", "var": "x", "body": op("==", json!({"local": "x"}), i(2))},
                {"op": "sort_by", "var": "x", "body": {"item": "threads", "key": {"local": "x"}, "field": "rank"}}
            ],
            "body": [{"el": "text", "value": {"item": "threads", "key": {"local": "t"}, "field": "title"}}]
        }]});
        let (t, errs) = build(&[("Root", &[], body)], "Root");
        let mut got = Vec::new();
        texts(&t, &mut got);
        assert_eq!(got, vec!["t3", "t1"]);
        assert!(errs.is_empty());
    }

    #[test]
    fn views_take_props_and_a_missing_view_is_a_strip() {
        let child = json!({"el": "text", "value": {"interp": [{"s": "n="}, {"local": "n"}]}});
        let root = json!({"el": "column", "children": [
            {"el": "if", "cond": {"b": true}, "then": [{"el": "view", "name": "Child", "props": {"n": {"state": "count"}}}], "else": []},
            {"el": "view", "name": "Gone", "props": {}}
        ]});
        let (t, errs) = build(&[("Root", &[], root), ("Child", &["n"], child)], "Root");
        let mut got = Vec::new();
        texts(&t, &mut got);
        assert_eq!(got, vec!["n=7".to_string(), "dev: Gone: no such view (not sent by the host)".to_string()]);
        assert_eq!(errs, vec!["dev: Gone: no such view (not sent by the host)".to_string()]);
    }

    #[test]
    fn a_failing_view_is_a_strip_and_its_neighbors_render() {
        let bad = json!({"el": "text", "value": {"state": "nope"}});
        let root = json!({"el": "column", "children": [
            {"el": "view", "name": "Bad", "props": {}},
            {"el": "text", "value": {"s": "still here"}}
        ]});
        let (t, errs) = build(&[("Root", &[], root), ("Bad", &[], bad)], "Root");
        let mut got = Vec::new();
        texts(&t, &mut got);
        assert_eq!(got, vec!["dev: Bad: no state `nope`".to_string(), "still here".to_string()]);
        assert_eq!(errs.len(), 1);
    }

    #[test]
    fn a_view_that_calls_itself_stops_at_the_depth_budget() {
        let body = json!({"el": "view", "name": "Loop", "props": {}});
        let (t, errs) = build(&[("Loop", &[], body)], "Loop");
        let mut got = Vec::new();
        texts(&t, &mut got);
        assert!(got[0].contains("nested deeper"));
        assert!(!errs.is_empty());
    }

    #[test]
    fn styles_arrive_in_pixels_and_components_get_snake_names() {
        let body = json!({"el": "column", "flags": ["items_center"], "style": {"gap": i(8), "w": {"f": 0.5}, "bg": i(0x112233)},
                          "hover": {"flags": [], "style": {"bg": i(0)}},
                          "on": {"click": {"action": "go", "args": [i(1)]}},
                          "children": [{"el": "component", "name": "ColorPicker", "props": {"value": i(3)}, "on_change": {"action": "set", "args": []}}]});
        let (t, _) = build(&[("Root", &[], body)], "Root");
        let Built::Box(spec, kids) = t else { panic!("a box") };
        assert_eq!(spec.flags, vec!["items_center"]);
        assert_eq!(spec.click, Some(("go".to_string(), vec![Val::I(1)])));
        assert_eq!(spec.hover, vec![Sty { key: "bg".into(), val: Val::I(0) }]);
        assert!(spec.style.contains(&Sty { key: "w".into(), val: Val::F(0.5) }));
        match &kids[0] {
            Built::Comp { name, props, on_change, .. } => {
                assert_eq!(name, "color_picker");
                assert_eq!(props, &vec![("value".to_string(), Val::I(3))]);
                assert_eq!(on_change, &Some(("set".to_string(), vec![])));
            }
            other => panic!("a component, got {other:?}"),
        }
    }

    #[test]
    fn select_options_are_strings() {
        assert_eq!(select_options(&Val::L(vec![Val::S("a".into()), Val::S("b".into())])), Ok(vec!["a".to_string(), "b".to_string()]));
        assert!(select_options(&Val::L(vec![Val::I(1)])).is_err());
        assert!(select_options(&Val::S("a".into())).is_err());
    }

    #[test]
    fn toggle_and_set_clicks_become_a_field_and_a_value() {
        let get = |f: &str| (f == "on").then_some(Val::B(false)).or((f == "n").then_some(Val::I(1)));
        let s = |x: &str| Val::S(x.into());
        assert_eq!(click_plan("__toggle", &[s("on")], &get), Ok(Some(("on".to_string(), Val::B(true)))));
        assert_eq!(click_plan("__set", &[s("plan"), s("pro")], &get), Ok(Some(("plan".to_string(), s("pro")))));
        assert_eq!(click_plan("go", &[Val::I(1)], &get), Ok(None));
        assert!(click_plan("__toggle", &[s("missing")], &get).is_err());
        assert!(click_plan("__toggle", &[s("n")], &get).is_err());
        assert!(click_plan("__set", &[s("plan")], &get).is_err());
    }

    #[test]
    fn a_select_reads_its_options_only_while_open() {
        let body = json!({"el": "select", "bind": "name", "options": {"call": "Pedals.names", "args": []},
                          "on_change": {"action": "recall", "args": []}});
        let table: HashMap<String, ViewDef> = HashMap::from([("Root".to_string(), ViewDef { props: vec![], body })]);
        let fe = BTreeMap::new();
        let mut closed = Builder::new(&T, &table, &fe, Limits::default());
        match closed.root("Root") {
            Built::Select { spec, bind, shown, options, on_change } => {
                assert_eq!((bind.as_deref(), shown.as_str()), (Some("name"), "ab"));
                assert!(options.is_empty());
                assert_eq!(on_change, Some(("recall".to_string(), vec![])));
                let mut open = Builder::new(&T, &table, &fe, Limits::default());
                open.open.insert(spec.id.clone());
                match open.root("Root") {
                    Built::Select { options, .. } => assert_eq!(options, vec!["a".to_string(), "b".to_string()]),
                    other => panic!("a select, got {other:?}"),
                }
            }
            other => panic!("a select, got {other:?}"),
        }
        assert!(closed.errors.is_empty());
    }

    #[test]
    fn times_repeats_its_body_with_the_index() {
        let body = json!({"el": "column", "children": [
            {"el": "times", "count": {"i": 3}, "var": "i", "body": [{"el": "text", "value": {"local": "i"}}]}
        ]});
        let table: HashMap<String, ViewDef> = HashMap::from([("Root".to_string(), ViewDef { props: vec![], body })]);
        let fe = BTreeMap::new();
        let mut b = Builder::new(&T, &table, &fe, Limits::default());
        match b.root("Root") {
            Built::Box(_, kids) => {
                let shown: Vec<String> = kids.iter().map(|k| match k {
                    Built::Text(_, s) => s.clone(),
                    other => panic!("a text, got {other:?}"),
                }).collect();
                assert_eq!(shown, vec!["0", "1", "2"]);
            }
            other => panic!("a column, got {other:?}"),
        }
        assert!(b.errors.is_empty());
    }

    #[test]
    fn a_virtual_list_builds_the_rows_near_the_view() {
        // 20 px rows, a list 200 px high in a window 300 px high: 15 rows of window, and one more for a row cut by an edge.
        let rows = |total: usize, top: f32, to: Option<(String, usize)>| {
            let seen = Scrolled { top, height: 200.0, row: 20.0, key: Some("a".into()) };
            let (near, l) = list_rows(total, &seen, to, 300.0);
            assert!(!l.again);
            (near, l.above, l.below, l.jump)
        };
        assert_eq!(rows(1000, 0.0, None), (0..16, 0.0, 19680.0, None));
        assert_eq!(rows(1000, 410.0, None), (20..36, 400.0, 19280.0, None));
        assert_eq!(rows(10, 0.0, None), (0..10, 0.0, 0.0, None), "a short list is built whole");
        assert_eq!(rows(100, 5000.0, None), (85..100, 1700.0, 0.0, None), "scrolled past the end: the last rows");
        // A new `scroll_to:` row is jumped to only as far as it takes to show it: down, up, and not at all when in view.
        assert_eq!(rows(1000, 400.0, Some(("b".into(), 500))), (491..507, 9820.0, 9860.0, Some(("b".to_string(), 9820.0))));
        assert_eq!(rows(1000, 400.0, Some(("b".into(), 5))), (5..21, 100.0, 19580.0, Some(("b".to_string(), 100.0))));
        assert_eq!(rows(1000, 400.0, Some(("b".into(), 22))), (20..36, 400.0, 19280.0, Some(("b".to_string(), 400.0))));
        assert_eq!(rows(1000, 400.0, Some(("a".into(), 500))), (20..36, 400.0, 19280.0, None), "the key it last jumped to");
        // Before the height of a row is known: the first rows, no jump yet, and one more frame when rows are left out.
        let first = |total: usize| list_rows(total, &Scrolled::default(), Some(("b".into(), 500)), 300.0);
        assert_eq!(first(1000), (0..64, List { above: 0.0, below: 0.0, jump: None, again: true }));
        assert_eq!(first(10), (0..10, List { above: 0.0, below: 0.0, jump: None, again: false }));
    }

    #[test]
    fn a_virtual_each_is_a_box_of_the_rows_near_the_view() {
        let body = json!({"el": "column", "children": [
            {"el": "each", "list": "threads", "var": "t", "virtual": true, "scroll_to": {"i": 3}, "body": [{"el": "text", "value": {"local": "t"}}]}
        ]});
        let table: HashMap<String, ViewDef> = HashMap::from([("Root".to_string(), ViewDef { props: vec![], body })]);
        let fe = BTreeMap::new();
        let list_box = |scrolled: HashMap<String, Scrolled>| {
            let mut b = Builder::new(&T, &table, &fe, Limits::default());
            b.scrolled = scrolled;
            match b.root("Root") {
                Built::Box(_, mut kids) => match kids.remove(0) {
                    Built::Box(spec, rows) => (spec, rows.len()),
                    other => panic!("the list's box, got {other:?}"),
                },
                other => panic!("a column, got {other:?}"),
            }
        };
        let (spec, rows) = list_box(HashMap::new());
        assert_eq!((spec.list.clone(), rows), (Some(List { above: 0.0, below: 0.0, jump: None, again: false }), 3), "the first frame");
        // 10 px rows in a list 20 px high: the jump to the last of the three rows leaves the first one out.
        let seen = Scrolled { top: 0.0, height: 20.0, row: 10.0, key: None };
        let (spec, rows) = list_box(HashMap::from([(spec.id, seen)]));
        assert_eq!((spec.list, rows), (Some(List { above: 10.0, below: 0.0, jump: Some(("3".into(), 10.0)), again: false }), 2));
    }

    #[test]
    fn a_value_select_shows_its_value_and_binds_nothing() {
        let body = json!({"el": "select", "value": {"s": "shown"}, "options": {"call": "Pedals.names", "args": []},
                          "on_change": {"action": "pick", "args": [{"i": 3}]}});
        let table: HashMap<String, ViewDef> = HashMap::from([("Root".to_string(), ViewDef { props: vec![], body })]);
        let fe = BTreeMap::new();
        let mut b = Builder::new(&T, &table, &fe, Limits::default());
        match b.root("Root") {
            Built::Select { bind, shown, on_change, .. } => {
                assert_eq!((bind, shown.as_str()), (None, "shown"));
                assert_eq!(on_change, Some(("pick".to_string(), vec![Val::I(3)])));
            }
            other => panic!("a select, got {other:?}"),
        }
        assert!(b.errors.is_empty());
    }

    #[test]
    fn snake_matches_gpui_dsl() {
        assert_eq!(snake("Knob"), "knob");
        assert_eq!(snake("ThreadRow"), "thread_row");
        assert_eq!(snake("Meris2Knob"), "meris2_knob");
    }
}

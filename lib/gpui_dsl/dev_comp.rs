// The dev host's interpreted components, in the app process (`--dev`). Do not edit.
//
// A child module of dev_host.rs (`#[path]`), so it reads the Builder's and Realize's private parts. Frames
// `{"k":"component", ...}` (TODO.md, "Dev host", "Frame format") put or replace a `ComponentDef`; a `component` node
// naming one is built here instead of through `dev_component`. Per use site (its place in the tree) the host keeps a
// `CompInst`: the props of the last render, the component's state, its laid-out bounds and those of its refs (from
// the previous frame, as compiled refs are), and whether the mouse is captured (`on_drag`).
//
// The pure parts (frame reading, the handler statement interpreter, paint commands) use no gpui and are unit-tested
// below; the gpui parts mirror what ComponentCompiler and ViewCompiler emit (emit.rb `component_rs`, view_compiler.rb
// `paint`, `ref_child`, `element_events`).

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use gpui::{
    canvas, point, prelude::*, px, rgb, AnyElement, App, Bounds, Context, DispatchPhase, Div, MouseButton, MouseDownEvent, MouseMoveEvent,
    MouseUpEvent, Pixels, Point, Window,
};
use serde_json::{Map, Value as J};

use super::*;

// ---- shared handles ----

/// A handle that `Built` nodes and event listeners share: equal when it is the same handle.
pub struct Shared<T>(pub Rc<T>);

impl<T> Clone for Shared<T> {
    fn clone(&self) -> Self {
        Shared(self.0.clone())
    }
}

impl<T> PartialEq for Shared<T> {
    fn eq(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.0, &other.0)
    }
}

impl<T> std::fmt::Debug for Shared<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Shared")
    }
}

// ---- the component frame ----

/// A handler: the names of its values (x, y, pressed) and its statements.
#[derive(Clone, Debug, PartialEq)]
pub struct Handler {
    pub params: Vec<String>,
    pub body: Vec<J>,
}

/// What a `{"k":"component"}` frame carries.
#[derive(Clone, Debug, PartialEq)]
pub struct ComponentDef {
    pub name: String,
    pub props: Vec<(String, Option<J>)>,
    pub states: Vec<(String, J)>,
    pub computed: Vec<(String, J)>,
    pub refs: Vec<String>,
    pub handlers: HashMap<String, Handler>,
    pub named: HashMap<String, Handler>,
    pub emits: Option<String>,
    pub body: J,
}

fn read_handler(h: &J) -> Result<Handler, String> {
    let m = h.as_object().ok_or("a handler is an object")?;
    let params = list_of(m, "params", "a handler")?
        .iter()
        .map(|p| p.as_str().map(String::from).ok_or_else(|| "a handler's `params` are names".to_string()))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Handler { params, body: list_of(m, "body", "a handler")?.clone() })
}

fn named_list(m: &Map<String, J>, key: &str, what: &str) -> Result<Vec<(String, J)>, String> {
    let mut out = Vec::new();
    for item in list_of(m, key, "a component")? {
        let im = item.as_object().ok_or_else(|| format!("{what} is an object"))?;
        let name = str_of(im, "name", what)?.to_string();
        let value = im.get(if key == "computed" { "body" } else { "default" }).ok_or_else(|| format!("{what} `{name}` needs its expression"))?;
        check_expr(value, 0).map_err(|e| format!("{what} `{name}`: {e}"))?;
        out.push((name, value.clone()));
    }
    Ok(out)
}

fn read_def(v: &J) -> Result<ComponentDef, String> {
    let m = v.as_object().ok_or("a frame is a JSON object")?;
    let name = str_of(m, "name", "a component")?.to_string();
    let mut props = Vec::new();
    for p in list_of(m, "props", "a component")? {
        let pm = p.as_object().ok_or("a prop is an object")?;
        let pn = str_of(pm, "name", "a prop")?.to_string();
        let default = match pm.get("default") {
            Some(d) => {
                check_expr(d, 0).map_err(|e| format!("prop `{pn}`: {e}"))?;
                Some(d.clone())
            }
            None => None,
        };
        props.push((pn, default));
    }
    let refs = list_of(m, "refs", "a component")?
        .iter()
        .map(|r| r.as_str().map(String::from).ok_or_else(|| "`refs` are names".to_string()))
        .collect::<Result<Vec<_>, _>>()?;
    let mut handlers = HashMap::new();
    for (k, h) in m.get("handlers").and_then(J::as_object).ok_or("a component needs `handlers` (an object)")? {
        handlers.insert(k.clone(), read_handler(h).map_err(|e| format!("handler `{k}`: {e}"))?);
    }
    let mut named = HashMap::new();
    for (k, h) in m.get("named").and_then(J::as_object).ok_or("a component needs `named` (an object)")? {
        named.insert(k.clone(), read_handler(h).map_err(|e| format!("handler `{k}`: {e}"))?);
    }
    let emits = match m.get("emits") {
        None | Some(J::Null) => None,
        Some(J::String(t)) => Some(t.clone()),
        Some(_) => return Err("`emits` is a type name or null".into()),
    };
    let body = m.get("body").ok_or("a component has a `body`")?.clone();
    check_node(&body, 0)?;
    let def = ComponentDef {
        name,
        props,
        states: named_list(m, "states", "a state")?,
        computed: named_list(m, "computed", "a computed value")?,
        refs,
        handlers,
        named,
        emits,
        body,
    };
    def.check()?;
    Ok(def)
}

/// A component frame as the host takes it; a bad one names the component and why.
pub fn parse_component(v: &J) -> Result<ComponentDef, FrameError> {
    let name = v.get("name").and_then(J::as_str).unwrap_or("frame").to_string();
    read_def(v).map_err(|msg| FrameError { name, msg })
}

impl ComponentDef {
    /// Handlers take the values their kind gives (x, y; moves also pressed), and call only handlers that exist.
    fn check(&self) -> Result<(), String> {
        for (k, h) in &self.handlers {
            let max = match k.as_str() {
                "mouse_down" | "mouse_up" | "drag" => 2,
                "mouse_move" => 3,
                _ => return Err(format!("unknown handler `{k}`")),
            };
            if h.params.len() > max {
                return Err(format!("handler `{k}` gives at most {max} values"));
            }
            check_stmts(&h.body, 0, false, Some((&self.named, self.emits.is_some()))).map_err(|e| format!("handler `{k}`: {e}"))?;
        }
        for (k, h) in &self.named {
            if h.params.len() > 3 {
                return Err(format!("handler `{k}` gives at most 3 values"));
            }
            check_stmts(&h.body, 0, false, Some((&self.named, self.emits.is_some()))).map_err(|e| format!("handler `{k}`: {e}"))?;
        }
        Ok(())
    }
}

/// The shape of a statement list: `set`/`let` (a name and a value), `if`, `emit`, `run` (a handler by name) and, in a
/// `paint` body (`paint`), `draw`. `ctx`: the named handlers and whether the component emits (None in `paint`).
pub fn check_stmts(list: &[J], depth: usize, paint: bool, ctx: Option<(&HashMap<String, Handler>, bool)>) -> Result<(), String> {
    if depth > MAX_DEPTH {
        return Err("statements nested too deeply".into());
    }
    for s in list {
        let m = s.as_object().ok_or("a statement is an object")?;
        let args = |want: Option<usize>| -> Result<usize, String> {
            let a = m.get("args").and_then(J::as_array).map(Vec::as_slice).unwrap_or(&[]);
            a.iter().try_for_each(|x| check_expr(x, 0))?;
            match want {
                Some(w) if w != a.len() => Err(format!("takes {w} value(s), got {}", a.len())),
                _ => Ok(a.len()),
            }
        };
        if let Some(k) = ["set", "let"].into_iter().find(|k| m.contains_key(*k)) {
            m[k].as_str().ok_or_else(|| format!("`{k}` names its target"))?;
            check_expr(m.get("value").ok_or_else(|| format!("`{k}` needs a `value`"))?, 0)?;
            if paint && k == "set" {
                return Err("`paint` draws; it does not change state".into());
            }
        } else if let Some(c) = m.get("if") {
            check_expr(c, 0)?;
            for branch in ["then", "else"] {
                check_stmts(list_of(m, branch, "`if`")?, depth + 1, paint, ctx)?;
            }
        } else if let Some(e) = m.get("emit") {
            match ctx {
                Some((_, true)) if !paint => check_expr(e, 0)?,
                _ => return Err("`emit` needs a component that declares `emits`, outside `paint`".into()),
            }
        } else if let Some(n) = m.get("run").and_then(J::as_str) {
            let (named, _) = ctx.filter(|_| !paint).ok_or("handlers are run from handlers, not from `paint`")?;
            let h = named.get(n).ok_or_else(|| format!("no handler `{n}`"))?;
            args(Some(h.params.len())).map_err(|e| format!("handler `{n}` {e}"))?;
        } else if let Some(d) = m.get("draw").and_then(J::as_str) {
            if !paint {
                return Err(format!("`{d}` draws only in `paint`"));
            }
            let want = match d {
                "rect" => 6,
                "circle" => 5,
                "line" => 7,
                "triangle" => 8,
                _ => return Err(format!("no drawing `{d}` (rect, circle, line, triangle)")),
            };
            args(Some(want)).map_err(|e| format!("`{d}` {e}"))?;
        } else {
            return Err(format!("not a statement: {s}"));
        }
    }
    Ok(())
}

/// A `paint` node's shape (its `style` and `flags` are checked as any element's).
pub fn check_paint(m: &Map<String, J>) -> Result<(), String> {
    let params = list_of(m, "params", "`paint`")?;
    if params.len() > 2 || !params.iter().all(J::is_string) {
        return Err("`paint` gives its width and height: `params` are at most two names".into());
    }
    check_stmts(list_of(m, "body", "`paint`")?, 0, true, None)
}

// ---- instances ----

/// What the host keeps per use site of an interpreted component, across renders.
#[derive(Debug, PartialEq)]
pub struct CompInst {
    /// The props of the last render (the use site's, defaults filled).
    pub props: Vec<(String, Val)>,
    pub states: Vec<(String, Val)>,
    /// The use site's `on_change`: the action and the literals ahead of the emitted value.
    pub on_change: Option<(String, Vec<Val>)>,
    /// The root's laid-out box in window pixels (x, y, width, height), from the previous frame.
    pub bounds: Rc<Cell<[f32; 4]>>,
    pub refs: Vec<(String, Rc<Cell<[f32; 4]>>)>,
    /// Pressed, and so receiving every mouse move until the release (`on_drag`).
    pub dragging: bool,
}

/// A component's definition with the instance a node renders: what listeners and paint closures hold.
pub struct CompCtx {
    pub def: Rc<ComponentDef>,
    pub inst: Rc<RefCell<CompInst>>,
}

/// The interpreted components: definitions by name, instances by use site (`Name@place in the tree`), and the
/// component being built (innermost last).
#[derive(Default)]
pub struct CompHost {
    pub defs: HashMap<String, Rc<ComponentDef>>,
    insts: RefCell<HashMap<String, Rc<RefCell<CompInst>>>>,
    used: RefCell<HashSet<String>>,
    scope: RefCell<Vec<Shared<CompCtx>>>,
}

impl CompHost {
    /// Starts a render: instances no use site named in the render before are dropped (their state with them).
    pub fn begin(&self) {
        let used = self.used.borrow();
        self.insts.borrow_mut().retain(|k, _| used.contains(k));
        drop(used);
        self.used.borrow_mut().clear();
    }

    /// The instance at a use site, made when new; its props are set, and its state and refs follow the definition
    /// (a state of the same name and kind keeps its value across an edit).
    pub fn instance(
        &self,
        key: &str,
        def: &ComponentDef,
        props: Vec<(String, Val)>,
        on_change: Option<(String, Vec<Val>)>,
    ) -> Result<Rc<RefCell<CompInst>>, String> {
        self.used.borrow_mut().insert(key.to_string());
        let inst = self
            .insts
            .borrow_mut()
            .entry(key.to_string())
            .or_insert_with(|| {
                Rc::new(RefCell::new(CompInst {
                    props: Vec::new(),
                    states: Vec::new(),
                    on_change: None,
                    bounds: Rc::new(Cell::new([0.0; 4])),
                    refs: Vec::new(),
                    dragging: false,
                }))
            })
            .clone();
        {
            let mut i = inst.borrow_mut();
            i.props = props;
            i.on_change = on_change;
            let mut states = Vec::new();
            for (n, d) in &def.states {
                let fresh = Ev::new(&NoEnv, Limits::default()).eval(d).map_err(|e| format!("state `{n}`: {e}"))?;
                let kept = i
                    .states
                    .iter()
                    .find(|(k, v)| k == n && std::mem::discriminant(v) == std::mem::discriminant(&fresh))
                    .map(|(_, v)| v.clone());
                states.push((n.clone(), kept.unwrap_or(fresh)));
            }
            i.states = states;
            let mut refs = Vec::new();
            for r in &def.refs {
                let cell = i.refs.iter().find(|(k, _)| k == r).map(|(_, c)| c.clone()).unwrap_or_else(|| Rc::new(Cell::new([0.0; 4])));
                refs.push((r.clone(), cell));
            }
            i.refs = refs;
        }
        Ok(inst)
    }
}

/// What a component's expressions can read besides its own scope: binding calls. (Its owner's state is not
/// reachable: a component reaches its owner only through `emit`.)
pub struct NoEnv;

impl Env for NoEnv {
    fn state(&self, _: &str) -> Option<Val> {
        None
    }
    fn item(&self, _: &str, _: &Val, _: &str) -> Option<Val> {
        None
    }
    fn keys(&self, _: &str) -> Vec<Val> {
        Vec::new()
    }
    fn window(&self, _: &str) -> Option<i64> {
        None
    }
    fn call(&self, name: &str, args: &[Val]) -> Result<Val, String> {
        dev_call(name, args)
    }
}

/// A component's names as the Ev's locals: its props, state as `@name`, `width` and `height` (its laid-out size),
/// `left(:ref)` `top(:ref)` `width(:ref)` `height(:ref)` of each ref (relative to the component), then each computed
/// value in order (each reads those before it).
pub fn fill_scope(ev: &mut Ev<'_>, def: &ComponentDef, inst: &CompInst) -> Result<(), String> {
    ev.locals.clear();
    for (n, v) in &inst.props {
        ev.locals.push((n.clone(), v.clone()));
    }
    for (n, v) in &inst.states {
        ev.locals.push((format!("@{n}"), v.clone()));
    }
    let b = inst.bounds.get();
    ev.locals.push(("width".to_string(), Val::F(b[2] as f64)));
    ev.locals.push(("height".to_string(), Val::F(b[3] as f64)));
    for (r, cell) in &inst.refs {
        let c = cell.get();
        for (what, v) in [("left", c[0] - b[0]), ("top", c[1] - b[1]), ("width", c[2]), ("height", c[3])] {
            ev.locals.push((format!("{what}(:{r})"), Val::F(v as f64)));
        }
    }
    for (n, body) in &def.computed {
        let v = ev.eval(body).map_err(|e| format!("computed `{n}`: {e}"))?;
        ev.locals.push((n.clone(), v));
    }
    Ok(())
}

// ---- the statement interpreter ----

#[derive(Clone, Debug, PartialEq)]
pub enum Cmd {
    Rect { x: f64, y: f64, w: f64, h: f64, color: i64, alpha: i64 },
    Circle { cx: f64, cy: f64, r: f64, color: i64, alpha: i64 },
    Line { x1: f64, y1: f64, x2: f64, y2: f64, width: f64, color: i64, alpha: i64 },
    Triangle { x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64, color: i64, alpha: i64 },
}

#[derive(Default)]
pub struct Out {
    /// The values `emit` reported, in order.
    pub emitted: Vec<Val>,
    /// What `paint` drew, in order.
    pub cmds: Vec<Cmd>,
}

fn cmd(name: &str, a: &[Val]) -> Result<Cmd, String> {
    let want = match name {
        "rect" => 6,
        "circle" => 5,
        "line" => 7,
        "triangle" => 8,
        _ => return Err(format!("no drawing `{name}`")),
    };
    if a.len() != want {
        return Err(format!("`{name}` takes {want} values, got {}", a.len()));
    }
    let f = |i: usize| a[i].as_f64().map_err(|e| format!("`{name}`, value {}: {e}", i + 1));
    let n = |i: usize| a[i].as_i64().map_err(|e| format!("`{name}`, value {}: {e}", i + 1));
    Ok(match name {
        "rect" => Cmd::Rect { x: f(0)?, y: f(1)?, w: f(2)?, h: f(3)?, color: n(4)?, alpha: n(5)? },
        "circle" => Cmd::Circle { cx: f(0)?, cy: f(1)?, r: f(2)?, color: n(3)?, alpha: n(4)? },
        "triangle" => Cmd::Triangle { x1: f(0)?, y1: f(1)?, x2: f(2)?, y2: f(3)?, x3: f(4)?, y3: f(5)?, color: n(6)?, alpha: n(7)? },
        _ => Cmd::Line { x1: f(0)?, y1: f(1)?, x2: f(2)?, y2: f(3)?, width: f(4)?, color: n(5)?, alpha: n(6)? },
    })
}

fn same_kind(name: &str, old: &Val, new: &Val) -> Result<(), String> {
    if std::mem::discriminant(old) == std::mem::discriminant(new) {
        Ok(())
    } else {
        Err(format!("`{name}` is {}, not {}", old.kind(), new.kind()))
    }
}

/// Runs statements over an Ev whose locals are a component's scope (`fill_scope`). A `set` changes the `@state` local
/// and re-evaluates the computed values, so later statements read them as compiled methods do.
pub struct Runner<'a> {
    pub ev: Ev<'a>,
    def: &'a ComponentDef,
    paint: bool,
    pub out: Out,
    depth: usize,
    /// Where the running handler's own names start in `ev.locals`: a `let` reaches no further down.
    pub base: usize,
}

impl<'a> Runner<'a> {
    pub fn new(env: &'a dyn Env, def: &'a ComponentDef, paint: bool) -> Self {
        Runner { ev: Ev::new(env, Limits::default()), def, paint, out: Out::default(), depth: 0, base: 0 }
    }

    /// A block: the names it makes are gone after it.
    pub fn exec(&mut self, stmts: &[J]) -> Result<(), String> {
        let mark = self.ev.locals.len();
        let r = self.exec_in(stmts);
        self.ev.locals.truncate(mark);
        r
    }

    fn refresh(&mut self) -> Result<(), String> {
        let def = self.def;
        for (n, body) in &def.computed {
            let v = self.ev.eval(body).map_err(|e| format!("computed `{n}`: {e}"))?;
            if let Some(i) = self.ev.locals.iter().rposition(|(k, _)| k == n) {
                self.ev.locals[i].1 = v;
            }
        }
        Ok(())
    }

    fn values(&mut self, m: &Map<String, J>) -> Result<Vec<Val>, String> {
        let mut out = Vec::new();
        for x in m.get("args").and_then(J::as_array).map(Vec::as_slice).unwrap_or(&[]) {
            out.push(self.ev.eval(x)?);
        }
        Ok(out)
    }

    fn exec_in(&mut self, stmts: &[J]) -> Result<(), String> {
        let def = self.def;
        for s in stmts {
            self.ev.step()?;
            let m = s.as_object().ok_or("a statement is an object")?;
            if let Some(n) = m.get("set").and_then(J::as_str) {
                let v = self.ev.eval(m.get("value").ok_or("`set` needs a `value`")?)?;
                let key = format!("@{n}");
                let i = self.ev.locals.iter().rposition(|(k, _)| *k == key).ok_or_else(|| format!("no state `@{n}`"))?;
                same_kind(&key, &self.ev.locals[i].1, &v)?;
                self.ev.locals[i].1 = v;
                self.refresh()?;
            } else if let Some(n) = m.get("let").and_then(J::as_str) {
                let v = self.ev.eval(m.get("value").ok_or("`let` needs a `value`")?)?;
                let base = self.base;
                match self.ev.locals[base..].iter().rposition(|(k, _)| k == n) {
                    Some(i) => {
                        same_kind(n, &self.ev.locals[base + i].1, &v)?;
                        self.ev.locals[base + i].1 = v;
                    }
                    None => self.ev.locals.push((n.to_string(), v)),
                }
            } else if let Some(c) = m.get("if") {
                let yes = self.ev.eval(c)?.as_bool()?;
                let branch = m.get(if yes { "then" } else { "else" }).and_then(J::as_array).map(Vec::as_slice).unwrap_or(&[]);
                self.exec(branch)?;
            } else if let Some(e) = m.get("emit") {
                let v = self.ev.eval(e)?;
                self.out.emitted.push(v);
            } else if let Some(n) = m.get("run").and_then(J::as_str) {
                let h = def.named.get(n).ok_or_else(|| format!("no handler `{n}`"))?;
                if self.depth >= 16 {
                    return Err(format!("handlers nested deeper than 16 (`{n}`)"));
                }
                let args = self.values(m)?;
                if args.len() != h.params.len() {
                    return Err(format!("handler `{n}` takes {} value(s), got {}", h.params.len(), args.len()));
                }
                let mark = self.ev.locals.len();
                let saved = std::mem::replace(&mut self.base, mark);
                for (p, v) in h.params.iter().zip(args) {
                    self.ev.locals.push((p.clone(), v));
                }
                self.depth += 1;
                let r = self.exec(&h.body);
                self.depth -= 1;
                self.base = saved;
                self.ev.locals.truncate(mark);
                r?;
            } else if let Some(d) = m.get("draw").and_then(J::as_str) {
                if !self.paint {
                    return Err(format!("`{d}` draws only in `paint`"));
                }
                let args = self.values(m)?;
                let c = cmd(d, &args)?;
                self.out.cmds.push(c);
            } else {
                return Err(format!("not a statement: {s}"));
            }
        }
        Ok(())
    }
}

/// Runs a handler of `def` against an instance with the values it is given (x, y, pressed, as many as it names). The
/// instance's state changes only if the handler finishes; the values it emitted come back, in order.
pub fn run_handler(def: &ComponentDef, inst: &mut CompInst, h: &Handler, args: &[Val]) -> Result<Vec<Val>, String> {
    let mut r = Runner::new(&NoEnv, def, false);
    fill_scope(&mut r.ev, def, inst)?;
    r.base = r.ev.locals.len();
    for (p, v) in h.params.iter().zip(args) {
        r.ev.locals.push((p.clone(), v.clone()));
    }
    r.exec(&h.body)?;
    for (n, slot) in inst.states.iter_mut() {
        let key = format!("@{n}");
        if let Some((_, v)) = r.ev.locals.iter().find(|(k, _)| *k == key) {
            *slot = v.clone();
        }
    }
    Ok(r.out.emitted)
}

/// What a `paint` body draws in an area `w` by `h`, over the locals the component had when it rendered.
pub fn paint_cmds(def: &ComponentDef, locals: &[(String, Val)], params: &[String], body: &[J], w: f64, h: f64) -> Result<Vec<Cmd>, String> {
    let mut r = Runner::new(&NoEnv, def, true);
    r.ev.locals = locals.to_vec();
    r.base = r.ev.locals.len();
    for (p, v) in params.iter().zip([Val::F(w), Val::F(h)]) {
        r.ev.locals.push((p.clone(), v));
    }
    r.exec(body)?;
    Ok(r.out.cmds)
}

// ---- pass 1: the component's body as plain data ----

/// What a body box of an interpreted component carries beyond a plain box.
#[derive(Clone, Debug, PartialEq)]
pub struct CExt {
    pub comp: Shared<CompCtx>,
    /// Cells that take this box's laid-out bounds: the component's own (its root) and a `ref:`'s.
    pub measure: Vec<Shared<Cell<[f32; 4]>>>,
    /// The component's root: `.relative()`, the lifecycle handlers, and the drag capture.
    pub root: bool,
    /// `on_mouse_down: :grab`: (mouse_down | mouse_move | mouse_up, handler name).
    pub events: Vec<(String, String)>,
}

/// Where an event goes: the root's lifecycle handler of its kind, or a named handler.
#[derive(Clone, Debug, PartialEq)]
pub enum Target {
    Root,
    Named(String),
}

/// Whether a node needs this module: a `paint`, a `ref:`, mouse events, or a component's root.
pub fn special(m: &Map<String, J>, el: &str) -> bool {
    el == "paint" || m.contains_key("ref") || m.contains_key("events") || m.get("root").and_then(J::as_bool) == Some(true)
}

impl Builder<'_> {
    /// A `component` node naming a component the host interprets.
    pub(super) fn is_icomp(&self, m: &Map<String, J>) -> bool {
        match (self.icomps, m.get("name").and_then(J::as_str)) {
            (Some(h), Some(n)) => h.defs.contains_key(n),
            _ => false,
        }
    }

    /// An interpreted component at a use site: props evaluated here (defaults for those not given), the instance found
    /// or made, and the body built in the component's own scope. An error in the body is a strip in its place.
    pub(super) fn icomp(&mut self, m: &Map<String, J>) -> Result<Built, String> {
        let name = m.get("name").and_then(J::as_str).ok_or("`component` needs a `name`")?;
        let host = self.icomps.ok_or("no components")?;
        let def = host.defs.get(name).cloned().ok_or_else(|| format!("no component `{name}`"))?;
        let spec = self.spec(m, Kind::Div, false)?;
        let mut props: Vec<(String, Val)> = Vec::new();
        for (k, e) in m.get("props").and_then(J::as_object).into_iter().flatten() {
            if !def.props.iter().any(|(n, _)| n == k) {
                return Err(format!("component `{name}` has no prop `{k}`"));
            }
            props.push((k.clone(), self.ev.eval(e).map_err(|e| format!("`{name}`, prop `{k}`: {e}"))?));
        }
        for (pn, default) in &def.props {
            if props.iter().any(|(k, _)| k == pn) {
                continue;
            }
            let d = default.as_ref().ok_or_else(|| format!("component `{name}` needs prop `{pn}`"))?;
            let v = Ev::new(&NoEnv, Limits::default()).eval(d).map_err(|e| format!("`{name}`, default of `{pn}`: {e}"))?;
            props.push((pn.clone(), v));
        }
        let on_change = match m.get("on_change") {
            Some(a) => Some(self.action(a)?),
            None => None,
        };
        if on_change.is_some() && def.emits.is_none() {
            return Err(format!("component `{name}` emits nothing, so it has no on_change"));
        }
        let key = format!("{name}@{}", spec.id);
        let inst = host.instance(&key, &def, props, on_change)?;
        let ctx = Shared(Rc::new(CompCtx { def: def.clone(), inst: inst.clone() }));
        let outer = std::mem::take(&mut self.ev.locals);
        let outer_nest = std::mem::replace(&mut self.nest, 0);
        host.scope.borrow_mut().push(ctx.clone());
        self.stack.push(name.to_string());
        self.path.push(name.to_string());
        let filled = fill_scope(&mut self.ev, &def, &inst.borrow());
        let built = match filled {
            Ok(()) => self.node(&def.body),
            Err(e) => Err(e),
        };
        self.path.pop();
        self.stack.pop();
        host.scope.borrow_mut().pop();
        self.nest = outer_nest;
        self.ev.locals = outer;
        let root = match built {
            Ok(b) => b,
            Err(e) => self.strip(name, &e),
        };
        Ok(Built::IComp { spec, root: Box::new(root) })
    }

    /// A box of the component being built that has a `ref:`, mouse events or is its root; or its `paint`.
    pub(super) fn cnode(&mut self, m: &Map<String, J>, el: &str) -> Result<Built, String> {
        let ctx = self
            .icomps
            .and_then(|h| h.scope.borrow().last().cloned())
            .ok_or_else(|| format!("`{el}` with `paint`, `ref`, mouse events or `root` is for components"))?;
        if el == "paint" {
            let spec = self.spec(m, Kind::Div, false)?;
            let params = list_of(m, "params", "`paint`")?.iter().filter_map(|p| p.as_str().map(String::from)).collect();
            let body = list_of(m, "body", "`paint`")?.clone();
            return Ok(Built::Paint { spec, params, body: Shared(Rc::new(body)), locals: self.ev.locals.clone(), comp: ctx });
        }
        let kind = match el {
            "column" => Kind::Col,
            "row" => Kind::Row,
            "div" => Kind::Div,
            _ => return Err(format!("`{el}` cannot be a component's root, ref or event target")),
        };
        let mut spec = self.spec(m, kind, true)?;
        let kids = self.nodes(m.get("children").and_then(J::as_array))?;
        let root = m.get("root").and_then(J::as_bool) == Some(true);
        let mut measure = Vec::new();
        {
            let inst = ctx.0.inst.borrow();
            if root {
                measure.push(Shared(inst.bounds.clone()));
            }
            if let Some(r) = m.get("ref").and_then(J::as_str) {
                let cell = inst.refs.iter().find(|(k, _)| k == r).map(|(_, c)| c.clone());
                measure.push(Shared(cell.ok_or_else(|| format!("no ref `{r}` in component `{}`", ctx.0.def.name))?));
            }
        }
        if !measure.is_empty() {
            spec.flags.push("relative".to_string());
        }
        let mut events = Vec::new();
        for (k, v) in m.get("events").and_then(J::as_object).into_iter().flatten() {
            let h = v.as_str().ok_or("an event names a handler")?;
            if !matches!(k.as_str(), "mouse_down" | "mouse_move" | "mouse_up") {
                return Err(format!("no event `{k}` (mouse_down, mouse_move, mouse_up)"));
            }
            if !ctx.0.def.named.contains_key(h) {
                return Err(format!("no handler `{h}` in component `{}`", ctx.0.def.name));
            }
            events.push((k.clone(), h.to_string()));
        }
        Ok(Built::Cbox { spec, kids, ext: CExt { comp: ctx, measure, root, events } })
    }
}

// ---- pass 2: elements ----

/// `canvas(...)` over its parent, filling it, that records the parent's bounds: how `ref:` and the component's own
/// size are measured (emit.rb `component_rs`, view_compiler.rb `ref_child`).
fn measure_el(cell: Rc<Cell<[f32; 4]>>) -> AnyElement {
    canvas(
        move |b: Bounds<Pixels>, _, _| cell.set([f32::from(b.origin.x), f32::from(b.origin.y), f32::from(b.size.width), f32::from(b.size.height)]),
        |_, _, _, _| {},
    )
    .absolute()
    .size_full()
    .into_any_element()
}

fn at(inst: &CompInst, p: Point<Pixels>) -> (f64, f64) {
    let b = inst.bounds.get();
    ((f32::from(p.x) - b[0]) as f64, (f32::from(p.y) - b[1]) as f64)
}

/// A mouse listener of one kind on a box: it hands the position (relative to the component) to `icomp_event`.
fn hook(d: Div, kind: &'static str, comp: Shared<CompCtx>, target: Target, cx: &mut Context<DevRoot>) -> Div {
    match kind {
        "mouse_down" => d.on_mouse_down(
            MouseButton::Left,
            cx.listener(move |this: &mut DevRoot, e: &MouseDownEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                this.icomp_event(&comp, "mouse_down", &target, e.position, true, cx);
            }),
        ),
        "mouse_move" => d.on_mouse_move(cx.listener(move |this: &mut DevRoot, e: &MouseMoveEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
            this.icomp_event(&comp, "mouse_move", &target, e.position, e.pressed_button == Some(MouseButton::Left), cx);
        })),
        _ => d.on_mouse_up(
            MouseButton::Left,
            cx.listener(move |this: &mut DevRoot, e: &MouseUpEvent, _: &mut Window, cx: &mut Context<DevRoot>| {
                this.icomp_event(&comp, "mouse_up", &target, e.position, true, cx);
            }),
        ),
    }
}

/// The root's lifecycle handlers it declares (a drag also needs the press), and the named handlers its elements ask for.
fn with_events(mut d: Div, ext: &CExt, cx: &mut Context<DevRoot>) -> Div {
    if ext.root {
        let has = |k: &str| ext.comp.0.def.handlers.contains_key(k);
        if has("mouse_down") || has("drag") {
            d = hook(d, "mouse_down", ext.comp.clone(), Target::Root, cx);
        }
        if has("mouse_move") {
            d = hook(d, "mouse_move", ext.comp.clone(), Target::Root, cx);
        }
        if has("mouse_up") {
            d = hook(d, "mouse_up", ext.comp.clone(), Target::Root, cx);
        }
    }
    for (kind, name) in &ext.events {
        let k: &'static str = match kind.as_str() {
            "mouse_down" => "mouse_down",
            "mouse_move" => "mouse_move",
            _ => "mouse_up",
        };
        d = hook(d, k, ext.comp.clone(), Target::Named(name.clone()), cx);
    }
    d
}

/// The drag capture: window-wide listeners, registered each frame as gpui's are, send every move to this component
/// while it is the one pressed; the release anywhere ends it (emit.rb `component_rs`, `on_drag`).
fn drag_el(comp: &Shared<CompCtx>, cx: &mut Context<DevRoot>) -> AnyElement {
    let me = cx.entity().downgrade();
    let comp = comp.clone();
    canvas(
        |_, _, _| (),
        move |_, _, window: &mut Window, _: &mut App| {
            let (moved, for_move) = (me.clone(), comp.clone());
            window.on_mouse_event(move |e: &MouseMoveEvent, phase: DispatchPhase, _: &mut Window, cx: &mut App| {
                if phase != DispatchPhase::Bubble {
                    return;
                }
                let _ = moved.update(cx, |root, cx| root.icomp_drag(&for_move, e, cx));
            });
            let for_up = comp.clone();
            window.on_mouse_event(move |_: &MouseUpEvent, phase: DispatchPhase, _: &mut Window, _: &mut App| {
                if phase == DispatchPhase::Bubble {
                    for_up.0.inst.borrow_mut().dragging = false;
                }
            });
        },
    )
    .absolute()
    .size_full()
    .into_any_element()
}

fn color(color: i64, alpha: i64) -> gpui::Hsla {
    let mut c = gpui::Hsla::from(rgb((color & 0xffffff) as u32));
    c.a = alpha.clamp(0, 100) as f32 / 100.0;
    c
}

/// One paint command in an area whose bounds are `b` (emit.rb `__rect`, `__circle`, `__line`, `__triangle`).
fn draw(window: &mut Window, b: Bounds<Pixels>, c: &Cmd) {
    let at = |x: f64, y: f64| point(b.origin.x + px(x as f32), b.origin.y + px(y as f32));
    match c {
        Cmd::Rect { x, y, w, h, color: col, alpha } => {
            window.paint_quad(gpui::fill(Bounds::new(at(*x, *y), gpui::size(px(*w as f32), px(*h as f32))), color(*col, *alpha)));
        }
        Cmd::Circle { cx, cy, r, color: col, alpha } => {
            let rr = point(px(*r as f32), px(*r as f32));
            let mut p = gpui::PathBuilder::fill();
            p.move_to(at(*cx, *cy - *r));
            p.arc_to(rr, px(0.0), false, true, at(*cx, *cy + *r));
            p.arc_to(rr, px(0.0), false, true, at(*cx, *cy - *r));
            p.close();
            if let Ok(path) = p.build() {
                window.paint_path(path, color(*col, *alpha));
            }
        }
        Cmd::Triangle { x1, y1, x2, y2, x3, y3, color: col, alpha } => {
            let mut p = gpui::PathBuilder::fill();
            p.move_to(at(*x1, *y1));
            p.line_to(at(*x2, *y2));
            p.line_to(at(*x3, *y3));
            p.close();
            if let Ok(path) = p.build() {
                window.paint_path(path, color(*col, *alpha));
            }
        }
        Cmd::Line { x1, y1, x2, y2, width, color: col, alpha } => {
            let mut p = gpui::PathBuilder::stroke(px(*width as f32));
            p.move_to(at(*x1, *y1));
            p.line_to(at(*x2, *y2));
            if let Ok(path) = p.build() {
                window.paint_path(path, color(*col, *alpha));
            }
        }
    }
}

thread_local! {
    static PAINT_ERROR: RefCell<String> = RefCell::new(String::new());
}

/// A failing `paint` runs every frame: its error is printed when it changes.
fn report_paint(name: &str, e: String) {
    let line = format!("dev: {name}: paint: {e}");
    PAINT_ERROR.with(|last| {
        if *last.borrow() != line {
            eprintln!("{line}");
            *last.borrow_mut() = line;
        }
    });
}

impl Realize<'_> {
    pub(super) fn ielement(&mut self, b: &Built, cx: &mut Context<DevRoot>) -> AnyElement {
        match b {
            Built::IComp { spec, root } => {
                let child = self.element(root, cx);
                let style = self.tweens.style(spec, self.now);
                let r = apply_style(div(), &spec.flags, &style).and_then(|d| finish(d, spec, vec![child], cx));
                self.done(spec, r)
            }
            Built::Cbox { spec, kids, ext } => {
                let mut children: Vec<AnyElement> = kids.iter().map(|k| self.element(k, cx)).collect();
                for cell in &ext.measure {
                    children.push(measure_el(cell.0.clone()));
                }
                if ext.root && ext.comp.0.def.handlers.contains_key("drag") {
                    children.push(drag_el(&ext.comp, cx));
                }
                let d = match spec.kind {
                    Kind::Col => div().flex().flex_col(),
                    Kind::Row => div().flex().flex_row(),
                    Kind::Div => div(),
                };
                let style = self.tweens.style(spec, self.now);
                let r = apply_style(d, &spec.flags, &style).map(|d| with_events(d, ext, cx)).and_then(|d| finish(d, spec, children, cx));
                self.done(spec, r)
            }
            Built::Paint { spec, params, body, locals, comp } => {
                let (params, body, locals, comp) = (params.clone(), body.clone(), locals.clone(), comp.clone());
                let el = canvas(
                    |_, _, _| (),
                    move |b: Bounds<Pixels>, _: (), window: &mut Window, _: &mut App| {
                        let started = std::time::Instant::now();
                        let (w, h) = (f32::from(b.size.width) as f64, f32::from(b.size.height) as f64);
                        match paint_cmds(&comp.0.def, &locals, &params, &body.0, w, h) {
                            Ok(cmds) => cmds.iter().for_each(|c| draw(window, b, c)),
                            Err(e) => report_paint(&comp.0.def.name, e),
                        }
                        super::note_paint(started);
                    },
                );
                let r = apply_style(el, &spec.flags, &spec.style).map(|e| e.into_any_element());
                self.done(spec, r)
            }
            _ => strip_el("dev: internal: not a component node"),
        }
    }
}

// ---- events and frames ----

impl DevRoot {
    /// A component frame or its deletion; false for any other frame.
    pub(super) fn icomp_frame(&mut self, payload: &[u8]) -> bool {
        let Ok(v) = serde_json::from_slice::<J>(payload) else { return false };
        match v.get("k").and_then(J::as_str) {
            Some("component") => {
                match parse_component(&v) {
                    Ok(def) => {
                        self.frame_errors.remove("frame");
                        self.frame_errors.remove(&def.name);
                        self.ihost.defs.insert(def.name.clone(), Rc::new(def));
                    }
                    Err(e) => {
                        eprintln!("dev: {}: {}", e.name, e.msg);
                        self.frame_errors.insert(e.name, e.msg);
                    }
                }
                true
            }
            Some("delete_component") => {
                if let Some(name) = v.get("name").and_then(J::as_str) {
                    self.frame_errors.remove(name);
                    self.ihost.defs.remove(name);
                }
                true
            }
            _ => false,
        }
    }

    /// A mouse event on a box of a component: a press starts the drag when the component has one; then the handler
    /// runs with the position relative to the component.
    fn icomp_event(&mut self, comp: &Shared<CompCtx>, kind: &str, target: &Target, pos: Point<Pixels>, pressed: bool, cx: &mut Context<DevRoot>) {
        let ctx = &comp.0;
        if kind == "mouse_down" && *target == Target::Root && ctx.def.handlers.contains_key("drag") {
            ctx.inst.borrow_mut().dragging = true;
        }
        let h = match target {
            Target::Root => ctx.def.handlers.get(kind),
            Target::Named(n) => ctx.def.named.get(n),
        };
        let Some(h) = h else { return };
        let (x, y) = at(&ctx.inst.borrow(), pos);
        self.icomp_fire(ctx, h, &[Val::F(x), Val::F(y), Val::B(pressed)], cx);
    }

    /// A window-wide mouse move: the component that is pressed gets it as `on_drag`; a move with the button up ends it.
    fn icomp_drag(&mut self, comp: &Shared<CompCtx>, e: &MouseMoveEvent, cx: &mut Context<DevRoot>) {
        let ctx = &comp.0;
        {
            let mut inst = ctx.inst.borrow_mut();
            if !inst.dragging {
                return;
            }
            if e.pressed_button != Some(MouseButton::Left) {
                inst.dragging = false;
                return;
            }
        }
        let Some(h) = ctx.def.handlers.get("drag") else { return };
        let (x, y) = at(&ctx.inst.borrow(), e.position);
        self.icomp_fire(ctx, h, &[Val::F(x), Val::F(y)], cx);
    }

    /// Runs a handler; what it emitted goes to the use site's `on_change` action (the value appended to its args), as
    /// the compiled component's emit does. A failure is a strip, as for any click.
    fn icomp_fire(&mut self, ctx: &CompCtx, h: &Handler, all: &[Val], cx: &mut Context<DevRoot>) {
        let args = &all[..h.params.len().min(all.len())];
        let ran = run_handler(&ctx.def, &mut ctx.inst.borrow_mut(), h, args);
        let result = ran.and_then(|emitted| {
            let target = ctx.inst.borrow().on_change.clone();
            let Some((action, extra)) = target else { return Ok(()) };
            for v in emitted {
                let mut a = extra.clone();
                a.push(v);
                self.store.update(cx, |st, cx| run_click(st, &action, &a, cx))?;
            }
            Ok(())
        });
        match result {
            Ok(()) => {
                self.frame_errors.remove("action");
            }
            Err(e) => {
                let line = format!("component `{}`: {e}", ctx.def.name);
                eprintln!("dev: {line}");
                self.frame_errors.insert("action".into(), line);
            }
        }
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn i(n: i64) -> J {
        json!({"i": n})
    }

    fn f(x: f64) -> J {
        json!({"f": x})
    }

    fn local(n: &str) -> J {
        json!({"local": n})
    }

    fn op(o: &str, a: J, b: J) -> J {
        json!({"op": o, "args": [a, b]})
    }

    fn meth(name: &str, recv: J, args: Vec<J>) -> J {
        json!({"method": name, "recv": recv, "args": args})
    }

    /// macrocosm's Knob `on :pick`, as the lowerer writes it.
    fn pick() -> J {
        let along = op("/", op("-", local("x"), local("left(:track)")), local("width(:track)"));
        let span = meth("to_f", op("-", local("max"), local("min")), vec![]);
        let v = op("+", local("min"), meth("round", op("*", meth("clamp", along, vec![f(0.0), f(1.0)]), span), vec![]));
        json!({"if": op(">", local("width(:track)"), f(0.0)), "else": [], "then": [
            {"let": "v", "value": v},
            {"if": op("!=", local("v"), local("value")), "then": [{"emit": local("v")}], "else": []}
        ]})
    }

    fn paint_body() -> Vec<J> {
        vec![
            json!({"let": "r", "value": op("/", meth("min", local("w"), vec![local("h")]), f(2.0))}),
            json!({"draw": "circle", "args": [op("/", local("w"), f(2.0)), op("/", local("h"), f(2.0)), local("r"), i(0xff0000), i(100)]}),
        ]
    }

    fn knob() -> J {
        json!({"k": "component", "name": "Knob",
            "props": [{"name": "value"}, {"name": "min", "default": i(0)}, {"name": "max", "default": i(127)}],
            "states": [], "computed": [], "refs": ["track"],
            "handlers": {
                "mouse_down": {"params": ["x"], "body": [{"run": "pick", "args": [local("x")]}]},
                "drag": {"params": ["x"], "body": [{"run": "pick", "args": [local("x")]}]}
            },
            "named": {"pick": {"params": ["x"], "body": [pick()]}},
            "emits": "i64",
            "body": {"el": "div", "root": true, "flags": ["relative"], "style": {"w": i(118), "h": i(118)}, "children": [
                {"el": "div", "ref": "track", "flags": ["absolute"], "style": {"w": i(118), "h": i(2)}, "children": []},
                {"el": "paint", "params": ["w", "h"], "flags": ["absolute"], "style": {"size": i(87)}, "body": paint_body()}
            ]}})
    }

    /// An instance of `def` with these props, its root 118 square and its `track` ref 118 wide at the top.
    fn instance(def: &ComponentDef, props: &[(&str, i64)]) -> Rc<RefCell<CompInst>> {
        let host = CompHost::default();
        let props = props.iter().map(|(k, v)| (k.to_string(), Val::I(*v))).collect();
        let inst = host.instance("k", def, props, None).unwrap();
        inst.borrow().bounds.set([0.0, 0.0, 118.0, 118.0]);
        if let Some((_, cell)) = inst.borrow().refs.first() {
            cell.set([0.0, 0.0, 118.0, 2.0]);
        }
        inst
    }

    fn fire(def: &ComponentDef, inst: &Rc<RefCell<CompInst>>, handler: &str, args: &[Val]) -> Result<Vec<Val>, String> {
        let h = def.handlers.get(handler).or_else(|| def.named.get(handler)).unwrap();
        let r = run_handler(def, &mut inst.borrow_mut(), h, args);
        r
    }

    #[test]
    fn a_component_frame_is_read_and_checked() {
        let def = parse_component(&knob()).unwrap();
        assert_eq!((def.name.as_str(), def.refs.clone(), def.emits.clone()), ("Knob", vec!["track".to_string()], Some("i64".to_string())));
        assert_eq!(def.props.len(), 3);
        assert!(def.props[0].1.is_none() && def.props[1].1.is_some());
        let with = |edit: &dyn Fn(&mut J)| {
            let mut v = knob();
            edit(&mut v);
            parse_component(&v).unwrap_err().msg
        };
        assert!(with(&|v| v["named"]["pick"]["body"] = json!([{"run": "nope", "args": []}])).contains("no handler `nope`"));
        assert!(with(&|v| v["named"]["pick"]["body"] = json!([{"draw": "rect", "args": []}])).contains("draws only in `paint`"));
        assert!(with(&|v| v["emits"] = J::Null).contains("emit"));
        assert!(with(&|v| v["handlers"]["drag"]["params"] = json!(["x", "y", "z"])).contains("at most 2"));
        assert!(with(&|v| v["handlers"]["hover"] = json!({"params": [], "body": []})).contains("unknown handler"));
        assert!(with(&|v| v["handlers"]["mouse_down"]["body"] = json!([{"run": "pick", "args": []}])).contains("takes 1"));
        assert!(with(&|v| v["body"]["children"][1]["body"] = json!([{"draw": "rect", "args": [i(1)]}])).contains("takes 6"));
        assert!(with(&|v| v["body"]["children"][1]["body"] = json!([{"set": "a", "value": i(1)}])).contains("does not change state"));
        assert_eq!(parse_component(&json!({"k": "component"})).unwrap_err().name, "frame");
    }

    #[test]
    fn a_press_emits_the_value_under_the_mouse_and_only_when_it_changes() {
        let def = parse_component(&knob()).unwrap();
        let inst = instance(&def, &[("value", 10), ("min", 0), ("max", 127)]);
        assert_eq!(fire(&def, &inst, "mouse_down", &[Val::F(59.0)]), Ok(vec![Val::I(64)]), "halfway along the strip");
        assert_eq!(fire(&def, &inst, "drag", &[Val::F(500.0)]), Ok(vec![Val::I(127)]), "past the end it holds at max");
        assert_eq!(fire(&def, &inst, "drag", &[Val::F(-30.0)]), Ok(vec![Val::I(0)]), "past the start it holds at min");
        let same = instance(&def, &[("value", 64), ("min", 0), ("max", 127)]);
        assert_eq!(fire(&def, &same, "mouse_down", &[Val::F(59.0)]), Ok(vec![]), "no emit when the value is the same");
        same.borrow().refs[0].1.set([0.0, 0.0, 0.0, 2.0]);
        assert_eq!(fire(&def, &same, "mouse_down", &[Val::F(59.0)]), Ok(vec![]), "an unmeasured strip does nothing");
    }

    fn toggle() -> ComponentDef {
        parse_component(&json!({"k": "component", "name": "Hold", "props": [], "refs": [],
            "states": [{"name": "held", "default": {"b": false}}],
            "computed": [{"name": "tint", "body": {"cond": local("@held"), "then": i(1), "else": i(2)}}],
            "handlers": {
                "mouse_down": {"params": [], "body": [{"set": "held", "value": {"b": true}},
                    {"if": op("==", local("tint"), i(1)), "then": [{"emit": i(7)}], "else": []}]},
                "mouse_up": {"params": ["x", "y"], "body": [{"set": "held", "value": {"b": false}}, {"emit": op("/", i(1), i(0))}]}
            },
            "named": {}, "emits": "i64", "body": {"el": "div", "children": []}}))
        .unwrap()
    }

    #[test]
    fn a_handler_writes_state_and_computed_values_follow() {
        let def = toggle();
        let inst = instance(&def, &[]);
        assert_eq!(inst.borrow().states, vec![("held".to_string(), Val::B(false))]);
        assert_eq!(fire(&def, &inst, "mouse_down", &[]), Ok(vec![Val::I(7)]), "`tint` read the new `@held`");
        assert_eq!(inst.borrow().states, vec![("held".to_string(), Val::B(true))]);
        let err = fire(&def, &inst, "mouse_up", &[Val::F(0.0), Val::F(0.0)]).unwrap_err();
        assert!(err.contains("divided by 0"), "{err}");
        assert_eq!(inst.borrow().states[0].1, Val::B(true), "a handler that fails changes nothing");
    }

    #[test]
    fn a_state_of_the_same_name_and_kind_survives_an_edit() {
        let def = toggle();
        let host = CompHost::default();
        let inst = host.instance("k", &def, vec![], None).unwrap();
        inst.borrow_mut().states[0].1 = Val::B(true);
        assert_eq!(host.instance("k", &def, vec![], None).unwrap().borrow().states[0].1, Val::B(true));
        let mut edited = def.clone();
        edited.states[0].1 = json!({"i": 0});
        assert_eq!(host.instance("k", &edited, vec![], None).unwrap().borrow().states[0].1, Val::I(0), "a new kind starts over");
    }

    #[test]
    fn paint_draws_over_the_snapshot_of_the_render() {
        let def = parse_component(&knob()).unwrap();
        let params = vec!["w".to_string(), "h".to_string()];
        let cmds = paint_cmds(&def, &[], &params, &paint_body(), 87.0, 59.0).unwrap();
        assert_eq!(cmds, vec![Cmd::Circle { cx: 43.5, cy: 29.5, r: 29.5, color: 0xff0000, alpha: 100 }]);
        let rect = json!({"draw": "rect", "args": [f(0.0), f(1.0), f(2.0), f(3.0), i(255), i(50)]});
        assert_eq!(paint_cmds(&def, &[], &params, &[rect], 1.0, 1.0), Ok(vec![Cmd::Rect { x: 0.0, y: 1.0, w: 2.0, h: 3.0, color: 255, alpha: 50 }]));
        let line = json!({"draw": "line", "args": [f(0.0), f(0.0), meth("sqrt", J::Null, vec![f(9.0)]), meth("sin", J::Null, vec![f(0.0)]), f(2.0), i(1), i(100)]});
        assert_eq!(
            paint_cmds(&def, &[], &params, &[line], 1.0, 1.0),
            Ok(vec![Cmd::Line { x1: 0.0, y1: 0.0, x2: 3.0, y2: 0.0, width: 2.0, color: 1, alpha: 100 }])
        );
        let bad = json!({"draw": "circle", "args": [i(1), f(1.0), f(1.0), i(0), i(100)]});
        assert!(paint_cmds(&def, &[], &params, &[bad], 1.0, 1.0).unwrap_err().contains("expected a float"));
        let locals = vec![("ring".to_string(), Val::I(0x123456))];
        let uses = json!({"draw": "circle", "args": [f(1.0), f(1.0), f(1.0), local("ring"), i(100)]});
        assert_eq!(
            paint_cmds(&def, &locals, &params, &[uses], 1.0, 1.0),
            Ok(vec![Cmd::Circle { cx: 1.0, cy: 1.0, r: 1.0, color: 0x123456, alpha: 100 }])
        );
    }

    fn build_root(host: &CompHost, props: J) -> (Built, Vec<String>) {
        let views: HashMap<String, ViewDef> =
            HashMap::from([("Root".to_string(), ViewDef { props: vec![], body: json!({"el": "component", "name": "Knob", "props": props}) })]);
        let fe = BTreeMap::new();
        let mut b = Builder::new(&NoEnv, &views, &fe, Limits::default());
        b.icomps = Some(host);
        let t = b.root("Root");
        (t, b.errors)
    }

    #[test]
    fn a_use_site_builds_the_body_with_its_root_ref_and_paint() {
        let mut host = CompHost::default();
        host.defs.insert("Knob".to_string(), Rc::new(parse_component(&knob()).unwrap()));
        let (t, errs) = build_root(&host, json!({"value": i(10)}));
        assert!(errs.is_empty(), "{errs:?}");
        let Built::IComp { root, .. } = t else { panic!("an interpreted component") };
        let Built::Cbox { spec, kids, ext } = *root else { panic!("the root box") };
        assert!(ext.root && ext.measure.len() == 1 && spec.flags.contains(&"relative".to_string()));
        assert_eq!(kids.len(), 2);
        match (&kids[0], &kids[1]) {
            (Built::Cbox { ext: track, .. }, Built::Paint { params, locals, .. }) => {
                assert!(!track.root && track.measure.len() == 1);
                assert_eq!(params, &vec!["w".to_string(), "h".to_string()]);
                assert!(locals.contains(&("value".to_string(), Val::I(10))) && locals.contains(&("max".to_string(), Val::I(127))));
            }
            other => panic!("a ref box and a paint, got {other:?}"),
        }
    }

    #[test]
    fn a_missing_or_unknown_prop_is_a_strip_naming_the_component() {
        let mut host = CompHost::default();
        host.defs.insert("Knob".to_string(), Rc::new(parse_component(&knob()).unwrap()));
        let (t, errs) = build_root(&host, json!({}));
        assert!(matches!(t, Built::Strip(_)));
        assert_eq!(errs, vec!["dev: Root: component `Knob` needs prop `value`".to_string()]);
        let (_, errs) = build_root(&host, json!({"value": i(1), "color": i(2)}));
        assert_eq!(errs, vec!["dev: Root: component `Knob` has no prop `color`".to_string()]);
    }

    #[test]
    fn instances_not_rendered_are_dropped_on_the_next_render() {
        let mut host = CompHost::default();
        host.defs.insert("Knob".to_string(), Rc::new(parse_component(&knob()).unwrap()));
        build_root(&host, json!({"value": i(1)}));
        host.begin();
        assert_eq!(host.insts.borrow().len(), 1, "it was used in the render before");
        host.begin();
        assert_eq!(host.insts.borrow().len(), 0, "and not in the one since");
    }
}

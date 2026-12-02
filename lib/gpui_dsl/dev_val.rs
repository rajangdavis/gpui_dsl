// The value the dev host and the compiled app exchange: state slots, action arguments, binding calls, component
// props. Do not edit.

/// A value by name, as the dev host sees the app. A list holds the elements of a `Vec`, or one tuple's values.
#[derive(Clone, Debug, PartialEq)]
pub enum Val {
    I(i64),
    F(f64),
    B(bool),
    S(String),
    L(Vec<Val>),
}

impl Val {
    /// What it is, for error messages.
    pub fn kind(&self) -> &'static str {
        match self {
            Val::I(_) => "an integer",
            Val::F(_) => "a float",
            Val::B(_) => "a bool",
            Val::S(_) => "a string",
            Val::L(_) => "a list",
        }
    }

    pub fn as_i64(&self) -> Result<i64, String> {
        match self {
            Val::I(v) => Ok(*v),
            v => Err(format!("expected an integer, got {}", v.kind())),
        }
    }

    pub fn as_f64(&self) -> Result<f64, String> {
        match self {
            Val::F(v) => Ok(*v),
            v => Err(format!("expected a float, got {}", v.kind())),
        }
    }

    pub fn as_bool(&self) -> Result<bool, String> {
        match self {
            Val::B(v) => Ok(*v),
            v => Err(format!("expected a bool, got {}", v.kind())),
        }
    }

    pub fn as_str(&self) -> Result<&str, String> {
        match self {
            Val::S(v) => Ok(v),
            v => Err(format!("expected a string, got {}", v.kind())),
        }
    }

    pub fn as_list(&self) -> Result<&[Val], String> {
        match self {
            Val::L(v) => Ok(v),
            v => Err(format!("expected a list, got {}", v.kind())),
        }
    }
}

impl From<i64> for Val {
    fn from(v: i64) -> Val {
        Val::I(v)
    }
}

impl From<f64> for Val {
    fn from(v: f64) -> Val {
        Val::F(v)
    }
}

impl From<bool> for Val {
    fn from(v: bool) -> Val {
        Val::B(v)
    }
}

impl From<String> for Val {
    fn from(v: String) -> Val {
        Val::S(v)
    }
}

impl TryFrom<Val> for i64 {
    type Error = String;

    fn try_from(v: Val) -> Result<i64, String> {
        v.as_i64()
    }
}

impl TryFrom<Val> for f64 {
    type Error = String;

    fn try_from(v: Val) -> Result<f64, String> {
        v.as_f64()
    }
}

impl TryFrom<Val> for bool {
    type Error = String;

    fn try_from(v: Val) -> Result<bool, String> {
        v.as_bool()
    }
}

impl TryFrom<Val> for String {
    type Error = String;

    fn try_from(v: Val) -> Result<String, String> {
        v.as_str().map(String::from)
    }
}

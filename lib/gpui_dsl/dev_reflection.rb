# frozen_string_literal: true

module GpuiDsl
  # `--dev`: what the compiled app also exposes by name, for the dev host that interprets view bodies at run time. The
  # state, actions, derives, components and bindings stay compiled; the host reaches them through `Val`:
  #
  #   state/src/dev_val.rs  `Val`, copied (dev_val.rs here)
  #   state/src/dev.rs      State::dev_get, dev_keys, dev_item
  #   store/src/dev.rs      Store::dev_act, dev_call, dev_component, and DEV_APP_DIR (the app file's folder, for `image`)
  #   store/src/dev_host.rs the interpreter: reads frames on stdin, DevRoot (the window's view), copied (dev_host.rs here)
  #   store/src/dev_comp.rs its interpreted components, a child module of dev_host (dev_comp.rs here)
  #   store/src/<comp>.rs   each used component's dev_sync (props by name)
  #
  # Mixed into Emitter. Without `--dev` none of it is emitted, so the workspace is byte-for-byte what it was.
  module DevReflection
    DEV_VAL = File.expand_path("dev_val.rs", __dir__)
    DEV_HOST = File.expand_path("dev_host.rs", __dir__)
    DEV_COMP = File.expand_path("dev_comp.rs", __dir__)

    # Rust for a `Result<T, String>` reading `v` (an expression of type Val or &Val) as a `ty`.
    def from_val(ty, v)
      case ty.kind
      when :i64 then "#{v}.as_i64()"
      when :f64 then "#{v}.as_f64()"
      when :bool then "#{v}.as_bool()"
      when :string then "#{v}.as_str().map(String::from)"
      # A list a connected part's operation takes (Bindings::CONNECTED_TYPES): each item read as its scalar.
      when :strings, :i64s, :f64s
        item = from_val(Ty.scalar(ty.kind.to_s.chomp("s").to_sym), "__i")
        "#{v}.as_list().and_then(|__l| __l.iter().map(|__i| #{item}).collect::<Result<Vec<_>, String>>())"
      when :tuples
        n = ty.name.size
        reads = ty.elems.each_index.map { |i| "#{from_val(ty.elems[i], "__t[#{i}]")}?" }
        ret = "(#{ty.elems.map(&:rust).join(', ')})"
        "#{v}.as_list().and_then(|__l| __l.iter().map(|__t| -> Result<#{ret}, String> {\n" \
          "    let __t = __t.as_list()?;\n" \
          "    if __t.len() != #{n} {\n        return Err(format!(\"expected #{n} values in a tuple, got {}\", __t.len()));\n    }\n" \
          "    Ok((#{reads.join(', ')}))\n}).collect::<Result<Vec<_>, String>>())"
      else raise "no Val reading for #{ty}"
      end
    end

    # Rust for a Val from the expression `expr` of type `ty`; nil for a type Val does not carry (a list of records).
    def to_val(ty, expr)
      case ty.kind
      when :i64, :f64, :bool, :string then "Val::from(#{expr}.clone())"
      when :tuples
        items = ty.elems.each_index.map { |i| "Val::from(__t.#{i}.clone())" }
        "Val::L(#{expr}.iter().map(|__t| Val::L(vec![#{items.join(', ')}])).collect())"
      end
    end

    # The fields with a generated setter `__set_<field>` (state and store): the ones a view binds; under dev every
    # scalar field the host can carry as a Val, so `dev_set` reaches it through the same path `bind:` uses.
    def dev_or_bound_setters
      return @p.setters unless @dev

      @app.slots.select { |sl| @p.setters.include?(sl) || dev_settable?(sl) }
    end

    def dev_settable?(sl) = sl.kind == :field && !to_val(sl.ty, "v").nil?

    # ---- state crate ----

    def dev_state_rs
      a = @app
      s = +"#{header}\n#{Emitter::ALLOW}\n\nuse crate::*;\n\nimpl State {\n"
      s << "    /// A scalar or derive slot by name (theme tokens included); None for a name that is not one.\n"
      s << "    pub fn dev_get(&self, name: &str) -> Option<Val> {\n        match name {\n"
      a.slots.reject { |sl| sl.kind == :list }.each do |sl|
        v = to_val(sl.ty, "self.#{sl.name}") or next
        s << "            #{GpuiDsl.rstr(sl.name)} => Some(#{v}),\n"
      end
      s << "            _ => None,\n        }\n    }\n"
      s << "\n    /// A list's keys, in order; empty for a name that is not a list.\n"
      s << "    pub fn dev_keys(&self, list: &str) -> Vec<Val> {\n        match list {\n"
      a.lists.each { |l| s << "            #{GpuiDsl.rstr(l.name)} => self.#{l.name}.keys().into_iter().map(Val::from).collect(),\n" }
      s << "            _ => Vec::new(),\n        }\n    }\n"
      s << "\n    /// One field of the list's item with this key; None when the list, key or field is not there.\n"
      s << "    pub fn dev_item(&self, list: &str, key: &Val, field: &str) -> Option<Val> {\n        match list {\n"
      a.lists.each do |l|
        rec = a.records[l.ty.name]
        s << "            #{GpuiDsl.rstr(l.name)} => {\n                let key: #{key_rust(l)} = key.clone().try_into().ok()?;\n"
        s << "                let item = self.#{l.name}.get(&key)?;\n                match field {\n"
        rec.fields.each do |f|
          v = to_val(f.ty, "item.#{f.name}") or next
          s << "                    #{GpuiDsl.rstr(f.name)} => Some(#{v}),\n"
        end
        s << "                    _ => None,\n                }\n            }\n"
      end
      s << "            _ => None,\n        }\n    }\n}\n"
    end

    # ---- store crate ----

    def dev_store_rs
      s = +"#{header}\n#{Emitter::ALLOW}\n\nuse gpui::{prelude::*, AnyView, App, Context, Entity, Window};\nuse crate::*;\n\n"
      s << "/// The folder of the app file: an `image` path is relative to it, as in the compiled app.\npub const DEV_APP_DIR: &str = #{GpuiDsl.rstr(@source_dir)};\n\n"
      s << dev_actions_rs << "\n" << dev_set_rs << "\n" << dev_call_rs << "\n" << dev_components_rs
    end

    # Each action by name, through the Store method the compiled views call, so Changes, stored fields, `after` and
    # the bindings' effects behave the same.
    def dev_actions_rs
      acts = @app.actions.values
      s = +"impl Store {\n    /// How many arguments the action takes; None for a name that is not an action.\n"
      s << "    pub fn dev_action_arity(name: &str) -> Option<usize> {\n        match name {\n"
      acts.each { |act| s << "            #{GpuiDsl.rstr(act.name)} => Some(#{act.params.size}),\n" }
      s << "            _ => None,\n        }\n    }\n"
      s << "\n    /// Runs an action by name. A wrong name, count or type is an Err naming the action.\n"
      s << "    pub fn dev_act(&mut self, name: &str, args: &[Val], cx: &mut Context<Self>) -> Result<(), String> {\n        match name {\n"
      acts.each do |act|
        n = act.name
        s << "            #{GpuiDsl.rstr(n)} => {\n                if args.len() != #{act.params.size} {\n"
        s << "                    return Err(format!(\"action `#{n}` takes #{act.params.size} argument(s), got {}\", args.len()));\n                }\n"
        act.params.each_with_index do |(pn, ty), i|
          s << "                let a#{i} = #{from_val(ty, "args[#{i}]")}.map_err(|e| format!(\"action `#{n}`, argument `#{pn}`: {e}\"))?;\n"
        end
        s << "                self.#{n}(#{act.params.each_index.map { |i| "a#{i}, " }.join}cx);\n                Ok(())\n            }\n"
      end
      s << "            _ => Err(format!(\"no action `{name}`\")),\n        }\n    }\n}\n"
    end

    # A scalar field by name, through the setter a compiled `bind:` calls (`Store::__set_<field>`), so a stored field
    # persists and `Changes` fire.
    def dev_set_rs
      s = +"impl Store {\n    /// Sets a scalar field by name, as a bound view does. A wrong name or type is an Err naming the field.\n"
      s << "    pub fn dev_set(&mut self, field: &str, v: Val, cx: &mut Context<Self>) -> Result<(), String> {\n        match field {\n"
      @app.slots.select { |sl| dev_settable?(sl) }.each do |sl|
        n = sl.name
        s << "            #{GpuiDsl.rstr(n)} => {\n"
        s << "                let a = #{from_val(sl.ty, "v")}.map_err(|e| format!(\"field `#{n}`: {e}\"))?;\n"
        s << "                self.__set_#{n}(a, cx);\n                Ok(())\n            }\n"
      end
      s << "            _ => Err(format!(\"no settable field `{field}`\")),\n        }\n    }\n}\n"
    end

    # Every function of every binding module as `Module.fn`: the wrappers the compiled views and actions call.
    def dev_call_rs
      s = +"/// A binding function by name, as `Meris.knob`. A function that answers nothing (an effect) gives an empty list, and\n"
      s << "/// runs at once rather than queued, as the compiled views never call it.\n"
      s << "pub fn dev_call(name: &str, args: &[Val]) -> Result<Val, String> {\n    match name {\n"
      @app.bindings.each_value do |b|
        b.fns.each_value do |f|
          next if f.cx # the clipboard's effects need the app, which a call by name has not: only an action queues them

          full = "#{b.module_name}.#{f.name}"
          s << "        #{GpuiDsl.rstr(full)} => {\n            if args.len() != #{f.params.size} {\n"
          s << "                return Err(format!(\"`#{full}` takes #{f.params.size} argument(s), got {}\", args.len()));\n            }\n"
          f.params.each_with_index do |(pn, ty), i|
            s << "            let a#{i} = #{from_val(ty, "args[#{i}]")}.map_err(|e| format!(\"`#{full}`, argument `#{pn}`: {e}\"))?;\n"
          end
          call = "#{b.wrapper(f)}(#{f.params.each_with_index.map { |(_, ty), i| "#{'&' if ty.kind == :string}a#{i}" }.join(', ')})"
          s << if f.returns.nil? then "            #{call};\n            Ok(Val::L(Vec::new()))\n"
               elsif f.returns.kind == :strings then "            Ok(Val::L(#{call}.into_iter().map(Val::from).collect()))\n"
               # A connected part's operation answers a Result: its refusal is this call's Err.
               elsif f.fallible then "            Ok(Val::from(#{call}?))\n"
               else "            Ok(Val::from(#{call}))\n"
               end
          s << "        }\n"
        end
      end
      s << "        _ => Err(format!(\"no binding function `{name}`\")),\n    }\n}\n"
    end

    # A component made as a compiled view site makes it (`Comp::new(emit, cx)`, props through `sync`), by name.
    def dev_components_rs
      s = +"/// A component the host made: its view to mount, and its props to set again on each render.\n"
      s << "pub struct DevComponent {\n    pub view: AnyView,\n    sync: Box<dyn Fn(&[(String, Val)], &mut App) -> Result<(), String>>,\n}\n\n"
      s << "impl DevComponent {\n    /// Props by name; one not named keeps its value. An equal value re-renders nothing, as in a compiled view.\n"
      s << "    pub fn sync(&self, props: &[(String, Val)], cx: &mut App) -> Result<(), String> {\n        (self.sync)(props, cx)\n    }\n}\n\n"
      s << "/// The `on_change: [:action, literals]` of a use site, checked: the component supplies the last argument.\n"
      s << "fn dev_on_change(comp: &str, emits: bool, on_change: Option<(&str, &[Val])>) -> Result<Option<(String, Vec<Val>)>, String> {\n"
      s << "    let Some((action, args)) = on_change else {\n        return Ok(None);\n    };\n"
      s << "    if !emits {\n        return Err(format!(\"component `{comp}` emits nothing, so it has no on_change\"));\n    }\n"
      s << "    match Store::dev_action_arity(action) {\n        None => Err(format!(\"on_change: no action `{action}`\")),\n"
      s << "        Some(n) if n != args.len() + 1 => Err(format!(\"on_change: action `{action}` takes {n} argument(s), and the component supplies the last\")),\n"
      s << "        Some(_) => Ok(Some((action.to_string(), args.to_vec()))),\n    }\n}\n\n"
      s << "/// A component by name (`knob`): its props by name, and the action its emitted value goes to, with the literals\n"
      s << "/// ahead of it. The emitted value runs the action through `Store::dev_act`; an Err is printed.\n"
      s << "pub fn dev_component(name: &str, store: &Entity<Store>, props: &[(String, Val)], on_change: Option<(&str, &[Val])>, cx: &mut App) -> Result<DevComponent, String> {\n"
      s << "    match name {\n"
      used_components.each do |c|
        if c.emits
          v = to_val(c.emits, "v") or raise "component #{c.name} emits #{c.emits}, which a Val cannot carry"
          s << "        #{GpuiDsl.rstr(c.snake)} => {\n            let target = dev_on_change(#{GpuiDsl.rstr(c.snake)}, true, on_change)?;\n"
          s << "            let emit: #{c.snake}::Emit = {\n                let store = store.clone();\n"
          s << "                Box::new(move |v: #{c.emits.rust}, _: &mut Window, cx: &mut App| {\n"
          s << "                    let Some((action, extra)) = &target else {\n                        return;\n                    };\n"
          s << "                    let mut args = extra.clone();\n                    args.push(#{v});\n"
          s << "                    if let Err(e) = store.update(cx, |s, cx| s.dev_act(action, &args, cx)) {\n"
          s << "                        eprintln!(\"dev host: {e}\");\n                    }\n                })\n            };\n"
        else
          s << "        #{GpuiDsl.rstr(c.snake)} => {\n            dev_on_change(#{GpuiDsl.rstr(c.snake)}, false, on_change)?;\n"
          s << "            let emit: #{c.snake}::Emit = Box::new(|_: (), _: &mut Window, _: &mut App| {});\n"
        end
        s << "            let e = cx.new(|cx| #{c.name}::new(emit, cx));\n            let sync_e = e.clone();\n"
        s << "            let sync = move |props: &[(String, Val)], cx: &mut App| sync_e.update(cx, |c, cx| c.dev_sync(props, cx));\n"
        s << "            sync(props, cx)?;\n            Ok(DevComponent { view: e.into(), sync: Box::new(sync) })\n        }\n"
      end
      s << "        _ => Err(format!(\"no component `{name}`\")),\n    }\n}\n"
    end

    # `sync` with the props named: the component module's half of `dev_component`.
    def dev_sync_rs(cc)
      c = cc.comp
      names = c.props.map(&:first)
      s = +"    /// `sync` for the dev host: props by name, and one not named keeps its value.\n"
      s << "    pub fn dev_sync(&mut self, __props: &[(String, Val)], cx: &mut Context<Self>) -> Result<(), String> {\n"
      c.props.each { |pn, _, _| s << "        let mut #{pn} = self.#{pn}.clone();\n" }
      s << "        for (__k, __v) in __props {\n            match __k.as_str() {\n"
      c.props.each do |pn, pty, _|
        s << "                #{GpuiDsl.rstr(pn)} => {\n"
        s << "                    #{pn} = #{from_val(pty, '__v')}.map_err(|e| format!(\"component `#{c.snake}`, prop `#{pn}`: {e}\"))?;\n                }\n"
      end
      s << "                _ => return Err(format!(\"component `#{c.snake}` has no prop `{__k}`\")),\n            }\n        }\n"
      s << "        self.sync(#{names.map { |n| "#{n}, " }.join}cx);\n        Ok(())\n    }\n\n"
    end
  end
end

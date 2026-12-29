//! No argument or field of a native function has a bare `u8`, `u16`, `i8` or
//! `i16`, and no cast cuts a number to 32 bits or fewer.
//!
//! The test reads the sources of this crate, so a new function that takes a bare
//! type fails here with its place. It finds the type in the arguments of a native
//! function, in the fields of a type with a derived decoder, in `decode::<T>()`,
//! `T::decode(term)` and `<T as Decoder>::decode(term)`, in a typed `let` of a decoded
//! value and in `macro_rules!`, each also through a type alias or a `use ... as` of any
//! module. It finds a cast to 32 bits or fewer, also through an alias and in the
//! arguments of a macro. A decoder written by hand has to be named in `DECODERS`.
//!
//! What the syntax does not show, it does not find:
//!
//! - `term.decode()?` whose type follows from a field, an argument or a return type.
//!   Write `decode::<T>()` or a typed `let` for a number.
//! - A type that arrives through a trait, such as `<T as Trait>::Item`, or as the
//!   argument of a macro, and what a procedural macro other than those of rustler makes.
//! - A cast that loses a sign and no bits, `x as u64` of a negative `x`, and one whose
//!   type the compiler infers, `x as _`.
//! - Bits that arithmetic drops: `x & 0xFF`, a shift, a remainder.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use syn::visit::{self, Visit};

/// The types whose decoder drops bits.
const BARE: [&str; 4] = ["u8", "u16", "i8", "i16"];

/// The types that a cast from a wider number cuts.
const CUT: [&str; 13] = [
    "u8", "u16", "u32", "i8", "i16", "i32", "c_char", "c_schar", "c_uchar", "c_short", "c_ushort",
    "c_int", "c_uint",
];

/// The types of `narrow.rs` that read a number whole.
const WHOLE: [&str; 2] = ["Bit", "Int"];

/// The decoders written by hand beside those of `narrow.rs` and `finite.rs`, each read for
/// the numbers that it takes.
const DECODERS: [(&str, &str); 4] = [
    ("has", "MaybeNonFiniteOpt"),
    ("iono", "EpochTerm"),
    ("oem", "SkipReason"),
    ("variational", "Method"),
];

/// The functions with a cast whose number is none of a caller, or whose range is
/// checked before the cast.
const CASTS: [(&str, &str); 9] = [
    ("nmea", "gga_quality"),
    ("ntrip", "count_time"),
    ("passes", "constellation_passes_impl"),
    ("passes", "constellation_exact_passes"),
    ("sp3", "civil_split"),
    ("sp3", "compare_civil_to_epoch"),
    ("time", "calendar_to_microseconds"),
    ("unix_compress", "decode_bounded"),
    ("unix_compress", "decode_codes"),
];

/// The traits whose derive writes a decoder.
const DECODED: [&str; 7] = [
    "NifException",
    "NifMap",
    "NifRecord",
    "NifStruct",
    "NifTaggedEnum",
    "NifTuple",
    "NifUntaggedEnum",
];

struct Source {
    name: String,
    file: syn::File,
}

/// The files of the crate without its tests.
fn sources() -> Vec<Source> {
    let mut sources = Vec::new();
    read(
        &Path::new(env!("CARGO_MANIFEST_DIR")).join("src"),
        &mut sources,
    );
    sources.sort_by(|a, b| a.name.cmp(&b.name));
    sources
}

fn read(folder: &Path, sources: &mut Vec<Source>) {
    for entry in fs::read_dir(folder).expect("the folder of the sources") {
        let path = entry.expect("an entry of the folder").path();
        if path.is_dir() {
            read(&path, sources);
        } else if path.extension().is_some_and(|extension| extension == "rs")
            && !path.ends_with("narrow/tests.rs")
        {
            let text = fs::read_to_string(&path).expect("a source file");
            sources.push(Source {
                name: path.file_stem().unwrap().to_string_lossy().into_owned(),
                file: syn::parse_file(&text).expect("a file of Rust"),
            });
        }
    }
}

/// The other names of types by that name, each with its file.
type Aliases<'a> = BTreeMap<String, Vec<(&'a str, syn::Type)>>;

/// The names that a type is written with, through the aliases it uses.
struct Names<'a> {
    file: &'a str,
    aliases: &'a Aliases<'a>,
    sought: &'a [&'a str],
    seen: BTreeSet<(&'a str, String)>,
    found: bool,
}

impl<'ast> Visit<'ast> for Names<'_> {
    fn visit_path(&mut self, path: &'ast syn::Path) {
        // A type of another module that has the name of one of `narrow.rs`.
        let of_another = path.segments.len() > 1
            && WHOLE.iter().any(|name| last(path) == *name)
            && path.segments[path.segments.len() - 2].ident != "narrow";
        self.found |= of_another;
        visit::visit_path(self, path);
    }

    fn visit_path_segment(&mut self, segment: &'ast syn::PathSegment) {
        let name = segment.ident.to_string();
        // What these hold is checked.
        if WHOLE.contains(&name.as_str()) {
            return;
        }
        self.found |= self.sought.contains(&name.as_str());
        self.alias(&name);
        visit::visit_path_segment(self, segment);
    }

    // The type of the elements of an array.
    fn visit_type_array(&mut self, array: &'ast syn::TypeArray) {
        self.visit_type(&array.elem);
    }
}

impl Names<'_> {
    fn alias(&mut self, name: &str) {
        let Some(found) = self.aliases.get(name) else {
            return;
        };
        let here = found.iter().any(|(file, _)| *file == self.file);
        for (file, of) in found {
            if (*file == self.file || !here) && self.seen.insert((file, name.to_string())) {
                let mut names = Names {
                    file,
                    aliases: self.aliases,
                    sought: self.sought,
                    seen: self.seen.clone(),
                    found: false,
                };
                names.visit_type(of);
                self.found |= names.found;
            }
        }
    }
}

/// Whether a type is written with one of the sought ones.
fn holds(file: &str, aliases: &Aliases<'_>, sought: &[&str], of: &syn::Type) -> bool {
    let mut names = Names {
        file,
        aliases,
        sought,
        seen: BTreeSet::new(),
        found: false,
    };
    names.visit_type(of);
    names.found
}

fn bare(file: &str, aliases: &Aliases<'_>, of: &syn::Type) -> bool {
    holds(file, aliases, &BARE, of)
}

fn last(path: &syn::Path) -> String {
    path.segments
        .last()
        .map(|segment| segment.ident.to_string())
        .unwrap_or_default()
}

/// The words of the tokens of a macro.
fn words(tokens: &str) -> Vec<&str> {
    tokens
        .split(|c: char| !(c.is_alphanumeric() || c == '_'))
        .filter(|word| !word.is_empty())
        .collect()
}

fn attribute(attributes: &[syn::Attribute], path: &str) -> bool {
    attributes.iter().any(|attribute| {
        let written: Vec<_> = attribute
            .path()
            .segments
            .iter()
            .map(|segment| segment.ident.to_string())
            .collect();
        written.join("::") == path
    })
}

/// Whether the attributes hold `#[name(word, ..)]`.
fn says(attributes: &[syn::Attribute], name: &str, words: &[&str]) -> bool {
    attributes.iter().any(|attribute| {
        let syn::Meta::List(list) = &attribute.meta else {
            return false;
        };
        list.path.is_ident(name)
            && list
                .tokens
                .to_string()
                .split(|c: char| !c.is_alphanumeric())
                .any(|word| words.contains(&word))
    })
}

fn is_test(attributes: &[syn::Attribute]) -> bool {
    says(attributes, "cfg", &["test"])
}

/// The functions that `nif_with_functions!` names: each is followed by the list
/// of its arguments.
fn with_functions(tokens: &str) -> Option<String> {
    let before = tokens.split('(').next()?;
    before.split_whitespace().last().map(str::to_string)
}

/// The functions generic over what they decode.
fn decoders(sources: &[Source]) -> BTreeSet<String> {
    struct Found(BTreeSet<String>);
    impl<'ast> Visit<'ast> for Found {
        fn visit_signature(&mut self, signature: &'ast syn::Signature) {
            struct Bound(bool);
            impl<'ast> Visit<'ast> for Bound {
                fn visit_path_segment(&mut self, segment: &'ast syn::PathSegment) {
                    self.0 |= segment.ident == "Decoder";
                    visit::visit_path_segment(self, segment);
                }
            }
            let mut bound = Bound(false);
            bound.visit_generics(&signature.generics);
            if bound.0 {
                self.0.insert(signature.ident.to_string());
            }
        }
    }
    let mut found = Found(BTreeSet::from(["decode".to_string()]));
    for source in sources {
        found.visit_file(&source.file);
    }
    found.0
}

/// What the test looks for in a file.
struct Check<'a> {
    file: &'a str,
    aliases: &'a Aliases<'a>,
    decoders: &'a BTreeSet<String>,
    with_functions: BTreeSet<String>,
    function: String,
    functions: usize,
    found: Vec<String>,
}

impl Check<'_> {
    fn refuse(&mut self, what: &str) {
        self.found.push(format!("{}.rs: {what}", self.file));
    }

    fn fields(&mut self, name: &syn::Ident, fields: &syn::Fields) {
        for (index, field) in fields.iter().enumerate() {
            if bare(self.file, self.aliases, &field.ty) {
                let field = field
                    .ident
                    .as_ref()
                    .map_or_else(|| index.to_string(), ToString::to_string);
                self.refuse(&format!("the field {field} of {name}"));
            }
        }
    }

    fn decodes(&self, attributes: &[syn::Attribute]) -> bool {
        says(attributes, "derive", &DECODED) && !says(attributes, "rustler", &["encode"])
    }

    /// Whether a word of a macro names one of the sought types.
    fn names(&self, sought: &[&str], word: &str) -> bool {
        syn::parse_str::<syn::Type>(word)
            .is_ok_and(|of| holds(self.file, self.aliases, sought, &of))
    }

    /// Whether the casts of the function are known.
    fn known(&self) -> bool {
        CASTS
            .iter()
            .any(|(file, function)| *file == self.file && *function == self.function)
    }

    /// Refuses a type of this file that has the name of one of `narrow.rs`.
    fn own_name(&mut self, name: &str) {
        if WHOLE.contains(&name) && self.file != "narrow" {
            self.refuse(&format!("another type named {name}"));
        }
    }

    fn turbofish(&mut self, name: &syn::Ident, arguments: &syn::AngleBracketedGenericArguments) {
        let bare = arguments.args.iter().any(|argument| {
            matches!(argument, syn::GenericArgument::Type(of) if bare(self.file, self.aliases, of))
        });
        if bare && self.decoders.contains(&name.to_string()) {
            self.refuse(&format!("{name}::<..> in {}", self.function));
        }
    }
}

/// Whether an expression calls one of the functions.
struct Calls<'a>(&'a BTreeSet<String>, bool);

impl<'ast> Visit<'ast> for Calls<'_> {
    fn visit_expr_method_call(&mut self, call: &'ast syn::ExprMethodCall) {
        self.1 |= self.0.contains(&call.method.to_string());
        visit::visit_expr_method_call(self, call);
    }

    fn visit_expr_path(&mut self, path: &'ast syn::ExprPath) {
        self.1 |= path
            .path
            .segments
            .last()
            .is_some_and(|segment| self.0.contains(&segment.ident.to_string()));
    }
}

impl<'ast> Visit<'ast> for Check<'_> {
    fn visit_item_mod(&mut self, module: &'ast syn::ItemMod) {
        if !is_test(&module.attrs) {
            visit::visit_item_mod(self, module);
        }
    }

    fn visit_item_type(&mut self, item: &'ast syn::ItemType) {
        self.own_name(&item.ident.to_string());
    }

    fn visit_item_use(&mut self, item: &'ast syn::ItemUse) {
        for (path, name) in imported(&item.tree) {
            if path.iter().rev().nth(1).is_none_or(|of| of != "narrow") {
                self.own_name(&name);
            }
        }
    }

    fn visit_item_impl(&mut self, item: &'ast syn::ItemImpl) {
        let decoder = item
            .trait_
            .as_ref()
            .is_some_and(|(_, path, _)| last(path) == "Decoder");
        if decoder && !["finite", "narrow"].contains(&self.file) {
            let name = match &*item.self_ty {
                syn::Type::Path(of) => last(&of.path),
                _ => "a type without a name".to_string(),
            };
            if !DECODERS.contains(&(self.file, name.as_str())) {
                self.refuse(&format!("the decoder of {name}"));
            }
        }
        visit::visit_item_impl(self, item);
    }

    fn visit_item_macro(&mut self, item: &'ast syn::ItemMacro) {
        if let (true, Some(name)) = (item.mac.path.is_ident("macro_rules"), &item.ident) {
            let tokens = item.mac.tokens.to_string();
            if words(&tokens).iter().any(|word| self.names(&BARE, word)) {
                self.refuse(&format!("the macro {name}"));
            }
        }
        visit::visit_item_macro(self, item);
    }

    // The arguments of a macro are no expressions here, so a cast in them is two words.
    fn visit_macro(&mut self, called: &'ast syn::Macro) {
        let tokens = called.tokens.to_string();
        let words = words(&tokens);
        let cuts = words.windows(3).any(|words| {
            words[1] == "as"
                && !words[0].starts_with(|c: char| c.is_ascii_digit())
                && self.names(&CUT, words[2])
        });
        if cuts && !self.known() {
            self.refuse(&format!(
                "a cast in {}! of {}",
                last(&called.path),
                self.function
            ));
        }
    }

    fn visit_item_struct(&mut self, item: &'ast syn::ItemStruct) {
        self.own_name(&item.ident.to_string());
        if self.decodes(&item.attrs) {
            self.fields(&item.ident, &item.fields);
        }
    }

    fn visit_item_enum(&mut self, item: &'ast syn::ItemEnum) {
        self.own_name(&item.ident.to_string());
        if self.decodes(&item.attrs) {
            for variant in &item.variants {
                self.fields(&item.ident, &variant.fields);
            }
        }
    }

    fn visit_item_fn(&mut self, item: &'ast syn::ItemFn) {
        if is_test(&item.attrs) || attribute(&item.attrs, "test") {
            return;
        }
        let name = item.sig.ident.to_string();
        let native = attribute(&item.attrs, "rustler::nif") || attribute(&item.attrs, "nif");
        if native || self.with_functions.contains(&name) {
            self.functions += 1;
            for (index, input) in item.sig.inputs.iter().enumerate() {
                let syn::FnArg::Typed(argument) = input else {
                    continue;
                };
                if bare(self.file, self.aliases, &argument.ty) {
                    self.refuse(&format!("the argument {} of {name}", index + 1));
                }
            }
        }
        let outer = std::mem::replace(&mut self.function, name);
        visit::visit_item_fn(self, item);
        self.function = outer;
    }

    fn visit_impl_item_fn(&mut self, item: &'ast syn::ImplItemFn) {
        let outer = std::mem::replace(&mut self.function, item.sig.ident.to_string());
        visit::visit_impl_item_fn(self, item);
        self.function = outer;
    }

    fn visit_local(&mut self, local: &'ast syn::Local) {
        if let (syn::Pat::Type(typed), Some(init)) = (&local.pat, &local.init) {
            let mut calls = Calls(self.decoders, false);
            calls.visit_expr(&init.expr);
            if calls.1 && bare(self.file, self.aliases, &typed.ty) {
                self.refuse(&format!("a decoded variable of {}", self.function));
            }
        }
        visit::visit_local(self, local);
    }

    fn visit_expr_method_call(&mut self, call: &'ast syn::ExprMethodCall) {
        if let Some(arguments) = &call.turbofish {
            self.turbofish(&call.method, arguments);
        }
        visit::visit_expr_method_call(self, call);
    }

    fn visit_expr_path(&mut self, path: &'ast syn::ExprPath) {
        if self.decoders.contains(&last(&path.path)) {
            // The type before the last `::`.
            let of = match &path.qself {
                Some(of) => (*of.ty).clone(),
                None => {
                    let mut of = path.path.clone();
                    of.segments.pop();
                    of.segments.pop_punct();
                    syn::Type::Path(syn::TypePath {
                        qself: None,
                        path: of,
                    })
                }
            };
            if bare(self.file, self.aliases, &of) {
                self.refuse(&format!(
                    "a type with ::{} in {}",
                    last(&path.path),
                    self.function
                ));
            }
        }
        visit::visit_expr_path(self, path);
    }

    fn visit_path_segment(&mut self, segment: &'ast syn::PathSegment) {
        if let syn::PathArguments::AngleBracketed(arguments) = &segment.arguments {
            self.turbofish(&segment.ident, arguments);
        }
        visit::visit_path_segment(self, segment);
    }

    fn visit_expr_cast(&mut self, cast: &'ast syn::ExprCast) {
        let cuts = holds(self.file, self.aliases, &CUT, &cast.ty);
        if cuts && !self.known() && !matches!(&*cast.expr, syn::Expr::Lit(_)) {
            self.refuse(&format!("a cast in {}", self.function));
        }
        visit::visit_expr_cast(self, cast);
    }
}

/// The places of a file that a number can be cut at, and how many native
/// functions were read.
fn check(
    source: &Source,
    aliases: &Aliases<'_>,
    decoders: &BTreeSet<String>,
) -> (Vec<String>, usize) {
    struct Macros(BTreeSet<String>);
    impl<'ast> Visit<'ast> for Macros {
        fn visit_macro(&mut self, called: &'ast syn::Macro) {
            if called
                .path
                .segments
                .last()
                .is_some_and(|segment| segment.ident == "nif_with_functions")
            {
                self.0.extend(with_functions(&called.tokens.to_string()));
            }
        }
    }
    let mut macros = Macros(BTreeSet::new());
    macros.visit_file(&source.file);
    let mut check = Check {
        file: &source.name,
        aliases,
        decoders,
        with_functions: macros.0,
        function: String::new(),
        functions: 0,
        found: Vec::new(),
    };
    check.visit_file(&source.file);
    (check.found, check.functions)
}

/// What a `use` brings: the path and the name that it has here.
fn imported(tree: &syn::UseTree) -> Vec<(Vec<String>, String)> {
    fn walk(tree: &syn::UseTree, path: &[String], found: &mut Vec<(Vec<String>, String)>) {
        let with = |name: &syn::Ident| [path, &[name.to_string()]].concat();
        match tree {
            syn::UseTree::Path(of) => walk(&of.tree, &with(&of.ident), found),
            syn::UseTree::Name(of) => found.push((with(&of.ident), of.ident.to_string())),
            syn::UseTree::Rename(of) => found.push((with(&of.ident), of.rename.to_string())),
            syn::UseTree::Group(of) => of.items.iter().for_each(|tree| walk(tree, path, found)),
            syn::UseTree::Glob(_) => {}
        }
    }
    let mut found = Vec::new();
    walk(tree, &[], &mut found);
    found
}

/// The other names in all modules: type aliases, associated types and `use ... as`.
fn aliases(sources: &[Source]) -> Aliases<'_> {
    struct Found<'a> {
        file: &'a str,
        aliases: Aliases<'a>,
    }
    impl Found<'_> {
        fn add(&mut self, name: String, of: syn::Type) {
            self.aliases.entry(name).or_default().push((self.file, of));
        }
    }
    impl<'ast> Visit<'ast> for Found<'_> {
        fn visit_item_type(&mut self, alias: &'ast syn::ItemType) {
            self.add(alias.ident.to_string(), (*alias.ty).clone());
        }

        fn visit_impl_item_type(&mut self, alias: &'ast syn::ImplItemType) {
            self.add(alias.ident.to_string(), alias.ty.clone());
        }

        fn visit_item_use(&mut self, item: &'ast syn::ItemUse) {
            for (path, name) in imported(&item.tree) {
                let of = path.last().filter(|of| **of != name);
                if let Some(of) = of.and_then(|of| syn::parse_str(of).ok()) {
                    self.add(name, of);
                }
            }
        }
    }
    let mut aliases = Aliases::new();
    for source in sources {
        let mut found = Found {
            file: &source.name,
            aliases,
        };
        found.visit_file(&source.file);
        aliases = found.aliases;
    }
    aliases
}

#[test]
fn no_number_of_a_caller_arrives_in_a_bare_narrow_type() {
    let sources = sources();
    let aliases = aliases(&sources);
    let decoders = decoders(&sources);
    let mut found = Vec::new();
    let mut functions = 0;
    for source in &sources {
        let (places, read) = check(source, &aliases, &decoders);
        found.extend(places);
        functions += read;
    }
    assert!(functions > 1000, "only {functions} native functions read");
    assert!(
        found.is_empty(),
        "take `narrow::Int` for a number of a caller, mark a type that only goes out \
         with `#[rustler(encode)]`, and convert with `try_from` instead of `as`:\n{}",
        found.join("\n")
    );
}

#[test]
fn the_reader_finds_each_place() {
    let source = |name: &str, text: &str| Source {
        name: name.to_string(),
        file: syn::parse_str(text).expect("a file of Rust"),
    };
    let sources = [
        source(
            "first",
            r#"
            type Row = (String, Option<u8>);
            type Out = (u8, u8);
            #[rustler::nif]
            fn direct(prn: u8) {}
            #[rustler::nif(schedule = "DirtyCpu")]
            fn nested(rows: Vec<(i32, u16)>) {}
            #[rustler::nif]
            fn through_an_alias(rows: Vec<Row>) {}
            fn of_the_macro(env: Env, channel: i8) {}
            nif_with_functions!(short of_the_macro(channel));
            #[derive(Debug, rustler::NifMap)]
            struct Taken { month: i16 }
            #[derive(NifTaggedEnum)]
            enum Choice { One(u8), Two }
            fn asks(term: Term) {
                let a = term.decode::<(bool, u8)>();
                let b: u16 = term.decode()?;
                let c = req::<Option<i8>>(term);
                let d = a as u32;
            }
            fn req<T: Decoder>(term: Term) {}
            "#,
        ),
        source(
            "second",
            r#"
            #[rustler::nif]
            fn checked(Int(prn): Int<u8>, rows: Vec<(i32, Int<u16>)>, wide: u32) -> u8 {
                let list: Vec<u8> = rows.collect();
                wide as u64
            }
            #[derive(NifMap)]
            #[rustler(encode)]
            struct Given { month: u8 }
            struct Internal { month: u8 }
            fn internal(month: u8) {}
            #[cfg(test)]
            mod tests { fn cast() { 300 as u8; x as u8; } }
            "#,
        ),
    ];
    let aliases = aliases(&sources);
    let decoders = decoders(&sources);
    assert_eq!(
        check(&sources[0], &aliases, &decoders).0,
        [
            "first.rs: the argument 1 of direct",
            "first.rs: the argument 1 of nested",
            "first.rs: the argument 1 of through_an_alias",
            "first.rs: the argument 2 of of_the_macro",
            "first.rs: the field month of Taken",
            "first.rs: the field 0 of Choice",
            "first.rs: decode::<..> in asks",
            "first.rs: a decoded variable of asks",
            "first.rs: req::<..> in asks",
            "first.rs: a cast in asks",
        ]
    );
    assert_eq!(
        check(&sources[1], &aliases, &decoders).0,
        Vec::<String>::new()
    );
}

#[test]
fn the_reader_finds_a_type_under_another_name() {
    let source = |name: &str, text: &str| Source {
        name: name.to_string(),
        file: syn::parse_str(text).expect("a file of Rust"),
    };
    let sources = [
        source(
            "hidden",
            r#"
            use std::primitive::u8 as Octet;
            use other::Int;
            mod inner { type Byte = u8; pub type Rows = Vec<Byte>; }
            struct Bit;
            #[nif]
            fn short(prn: u8) {}
            #[nif]
            fn renamed(prn: Option<Octet>) {}
            #[nif]
            fn of_a_module(rows: inner::Rows) {}
            #[nif]
            fn of_another(prn: other::Int<u8>) {}
            fn asks(term: Term) {
                let a = u8::decode(term);
                let b = <u16 as Decoder>::decode(term);
                let c = Vec::<Octet>::decode(term);
                let d = inner::Rows::decode(term);
                let e = a as Byte;
                let f = a as std::os::raw::c_int;
                let g = format!("{}", a as u16);
            }
            struct Own(u8);
            impl<'a> rustler::Decoder<'a> for Own {
                type Held = i8;
                fn decode(term: Term<'a>) -> NifResult<Self> { term.decode::<Self::Held>() }
            }
            macro_rules! made { ($name:ident) => { #[rustler::nif] fn $name(prn: u8) {} }; }
            fn of_a_function() { macro_rules! inner { () => { x as Octet }; } }
            "#,
        ),
        source(
            "right",
            r#"
            use crate::narrow::{Bit, Int};
            use other::Error as E;
            #[nif]
            fn whole(bits: Vec<Bit>, prn: narrow::Int<u8>) -> u8 {}
            fn asks(term: Term) {
                let a = Int::<u8>::decode(term);
                let b = Message::decode(term);
                let c = format!("{}", 5 as u8);
                let d = u8::try_from(a);
                Err(E::Other)
            }
            macro_rules! held { ($value:expr) => { u32::try_from($value) }; }
            "#,
        ),
    ];
    let aliases = aliases(&sources);
    let decoders = decoders(&sources);
    assert_eq!(
        check(&sources[0], &aliases, &decoders).0,
        [
            "hidden.rs: another type named Int",
            "hidden.rs: another type named Bit",
            "hidden.rs: the argument 1 of short",
            "hidden.rs: the argument 1 of renamed",
            "hidden.rs: the argument 1 of of_a_module",
            "hidden.rs: the argument 1 of of_another",
            "hidden.rs: a type with ::decode in asks",
            "hidden.rs: a type with ::decode in asks",
            "hidden.rs: a type with ::decode in asks",
            "hidden.rs: a type with ::decode in asks",
            "hidden.rs: a cast in asks",
            "hidden.rs: a cast in asks",
            "hidden.rs: a cast in format! of asks",
            "hidden.rs: the decoder of Own",
            "hidden.rs: decode::<..> in decode",
            "hidden.rs: the macro made",
            "hidden.rs: the macro inner",
            "hidden.rs: a cast in macro_rules! of of_a_function",
        ]
    );
    assert_eq!(
        check(&sources[1], &aliases, &decoders).0,
        Vec::<String>::new()
    );
}

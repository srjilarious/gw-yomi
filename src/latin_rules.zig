// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Deinflection rules for German, French and Spanish: `dict.deinflect_rules`
//! for the spaced languages.
//!
//! **Small on purpose.** The Wiktionary dictionaries these languages are
//! read with list nearly every inflected form as its own row pointing at
//! the lemma (`dict.parseRedirect`): Häuser, ging, mangeait and
//! hablábamos are all there. So these tables only cover what that data
//! leaves out, mostly following Yomitan's own transforms for each
//! language (`ext/js/language/{de,fr,es}/*-transforms.js`, GPL-3.0):
//!
//! - **German:** the regular past participle (ge-...-t), with a separable
//!   prefix (aufgemacht) or an inseparable one and no ge- (beeidet,
//!   verkauft), -ieren verbs (studiert), the present participle
//!   (kläffend), the zu-infinitive (anzufangen), -ung/-bar/-heit
//!   derivations and the un- negative. Then the adjective endings on top
//!   of any of those: Wiktionary has a row for "schönen", but none for a
//!   participle used as an adjective ("kläffende Hunde", "beeideter
//!   Zeuge"), nor for most comparatives and superlatives declined. The
//!   separated prefix itself ("fängt ... an") isn't a rule:
//!   `dict.lookupIn` looks for it at the end of the clause.
//! - **French:** plural and feminine endings, and the past participle,
//!   for the words Wiktionary has no form row for, and -ment adverbs
//!   (lentement, couramment, évidemment).
//! - **Spanish:** plural and feminine endings, participles, the pronouns
//!   attached to an infinitive, gerund or imperative (comérselo,
//!   pídeselo; `latin.variants` takes the stress mark back off the stem
//!   that leaves behind), diminutives (perrito, cafecito, poquito),
//!   -ísimo superlatives and -mente adverbs. A diminutive or superlative
//!   can lose the base word's stress mark (rápido, rapidísimo), so a form
//!   a Spanish rule makes is also matched with its accents ignored
//!   (`dict.Search.queryForm`).
//!
//! Conditions are the coarse parts of speech the dictionaries tag rows
//! with (`dict.cond.pos_*`).

const std = @import("std");
const dict = @import("dict.zig");

const Rule = dict.DeinflectRule;
const cond = dict.cond;
const Conditions = dict.Conditions;

fn suffix(in: []const u8, out: []const u8, ci: Conditions, co: Conditions, reason: []const u8) Rule {
    return .{ .kana_in = in, .kana_out = out, .conditions_in = ci, .conditions_out = co, .reason = reason };
}

fn prefixed(p_in: []const u8, p_out: []const u8, in: []const u8, out: []const u8, ci: Conditions, co: Conditions, reason: []const u8) Rule {
    return .{ .prefix_in = p_in, .prefix_out = p_out, .kana_in = in, .kana_out = out, .conditions_in = ci, .conditions_out = co, .reason = reason };
}

const adj_or_n = cond.pos_adj.unionWith(cond.pos_n);
const adj_or_v = cond.pos_adj.unionWith(cond.pos_v);
/// What a Spanish diminutive can be made on, and be: a noun or adjective,
/// or an adverb (ahorita).
const dim_in = adj_or_n.unionWith(cond.pos_adv);
const dim_out = dim_in;

// ─── German ──────────────────────────────────────────────────────────

/// Yomitan's list of German separable verb prefixes (after
/// https://www.dartmouth.edu/~deutsch/Grammatik/Wortbildung/Separables.html).
pub const german_separable_prefixes = [_][]const u8{
    "ab",        "an",        "auf",    "aus",     "auseinander", "bei",     "da",       "dabei",    "dar",   "daran",
    "dazwischen", "durch",    "ein",    "empor",   "entgegen",    "entlang", "entzwei",  "fehl",     "fern",  "fest",
    "fort",      "frei",      "gegenüber", "gleich", "heim",      "her",     "herab",    "heran",    "herauf", "heraus",
    "herbei",    "herein",    "herüber", "herum",  "herunter",    "hervor",  "hin",      "hinab",    "hinauf", "hinaus",
    "hinein",    "hinterher", "hinunter", "hinweg", "hinzu",      "hoch",    "los",      "mit",      "nach",  "nebenher",
    "nieder",    "statt",     "um",     "vor",     "voran",       "voraus",  "vorbei",   "vorüber",  "vorweg", "weg",
    "weiter",    "wieder",    "zu",     "zurecht", "zurück",      "zusammen",
};

/// The verb prefixes that never separate, so their past participle has
/// no ge- (beeidet, verkauft, zerbrochen).
pub const german_inseparable_prefixes = [_][]const u8{
    "be", "emp", "ent", "er", "ge", "miss", "ver", "zer",
};

/// How German's rules chain, outermost first:
///
///   kläffende   as written: anything
///   -> kläffend  declined, -e -> adjective or verb form
///   -> kläffen   present participle -> verb
///
/// The declension endings come off the text as written only (an empty
/// `conditions_in`): an adjective takes one ending, at the very end.
/// What's left is an adjective *or a verb form*, because a participle's
/// own Wiktionary row ("gefangen", "beeidet") is tagged as a form of the
/// verb, and following it is how a strong participle like "gefangene"
/// reaches fangen. The participle, comparative, superlative, un- and
/// -bar rules then take that adjective in.
pub const german = blk: {
    @setEvalBranchQuota(200_000);
    var rules: []const Rule = &.{
        suffix("e", "", cond.none, adj_or_v, "declined"),
        suffix("en", "", cond.none, adj_or_v, "declined"),
        suffix("em", "", cond.none, adj_or_v, "declined"),
        suffix("er", "", cond.none, adj_or_v, "declined"),
        suffix("es", "", cond.none, adj_or_v, "declined"),
        suffix("er", "", cond.pos_adj, cond.pos_adj, "comparative"),
        suffix("st", "", cond.pos_adj, cond.pos_adj, "superlative"),
        suffix("est", "", cond.pos_adj, cond.pos_adj, "superlative"),
        suffix("end", "en", adj_or_v, cond.pos_v, "present participle"),
        suffix("elnd", "eln", adj_or_v, cond.pos_v, "present participle"),
        suffix("ernd", "ern", adj_or_v, cond.pos_v, "present participle"),
        suffix("iert", "ieren", adj_or_v, cond.pos_v, "past participle"),
        suffix("ung", "en", cond.none, cond.pos_v, "nominalization"),
        suffix("lung", "eln", cond.none, cond.pos_v, "nominalization"),
        suffix("rung", "rn", cond.none, cond.pos_v, "nominalization"),
        suffix("bar", "en", cond.pos_adj, cond.pos_v, "-bar"),
        suffix("bar", "n", cond.pos_adj, cond.pos_v, "-bar"),
        prefixed("un", "", "", "", cond.pos_adj, cond.pos_adj, "negative"),
        prefixed("ge", "", "t", "en", adj_or_v, cond.pos_v, "past participle"),
        prefixed("ge", "", "et", "en", adj_or_v, cond.pos_v, "past participle"),
        prefixed("ge", "", "t", "n", adj_or_v, cond.pos_v, "past participle"),
        suffix("heit", "", cond.pos_n, adj_or_n, "-heit"),
        suffix("keit", "", cond.pos_n, adj_or_n, "-keit"),
    };
    for (german_inseparable_prefixes) |p| {
        rules = rules ++ &[_]Rule{
            prefixed(p, p, "t", "en", adj_or_v, cond.pos_v, "past participle"),
            prefixed(p, p, "et", "en", adj_or_v, cond.pos_v, "past participle"),
            prefixed(p, p, "t", "n", adj_or_v, cond.pos_v, "past participle"),
        };
    }
    for (german_separable_prefixes) |p| {
        rules = rules ++ &[_]Rule{
            prefixed(p ++ "ge", p, "t", "en", adj_or_v, cond.pos_v, "past participle"),
            prefixed(p ++ "ge", p, "et", "en", adj_or_v, cond.pos_v, "past participle"),
            prefixed(p ++ "ge", p, "t", "n", adj_or_v, cond.pos_v, "past participle"),
            prefixed(p ++ "zu", p, "", "", cond.none, cond.pos_v, "zu-infinitive"),
        };
    }
    break :blk rules[0..rules.len].*;
};

// ─── French ──────────────────────────────────────────────────────────

pub const french = [_]Rule{
    suffix("s", "", cond.none, adj_or_n, "plural"),
    suffix("x", "", cond.none, adj_or_n, "plural"),
    suffix("aux", "al", cond.none, adj_or_n, "plural"),
    suffix("e", "", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("euse", "eux", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("ive", "if", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("ère", "er", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("enne", "en", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("onne", "on", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("elle", "el", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("ette", "et", cond.pos_adj, cond.pos_adj, "feminine"),
    suffix("é", "er", cond.pos_adj, cond.pos_v, "past participle"),
    suffix("i", "ir", cond.pos_adj, cond.pos_v, "past participle"),
    suffix("u", "re", cond.pos_adj, cond.pos_v, "past participle"),
    suffix("ant", "er", cond.none, cond.pos_v, "present participle"),
    suffix("issant", "ir", cond.none, cond.pos_v, "present participle"),
    // The adverb is made on the feminine (lente-ment), which the
    // feminine rule then takes back to lent; -amment and -emment stand
    // for -ant and -ent.
    suffix("ment", "", cond.none, cond.pos_adj, "-ment"),
    suffix("amment", "ant", cond.none, cond.pos_adj, "-ment"),
    suffix("emment", "ent", cond.none, cond.pos_adj, "-ment"),
};

// ─── Spanish ─────────────────────────────────────────────────────────

/// The pronouns that attach to the end of an infinitive, gerund or
/// imperative, alone and in their usual pairs (indirect then direct).
const spanish_clitics = blk: {
    @setEvalBranchQuota(100_000);
    const single = [_][]const u8{ "me", "te", "se", "nos", "os", "lo", "la", "los", "las", "le", "les" };
    const first = [_][]const u8{ "me", "te", "se", "nos", "os" };
    const second = [_][]const u8{ "lo", "la", "los", "las" };
    var all: []const []const u8 = &single;
    for (first) |f| {
        for (second) |s| all = all ++ &[_][]const u8{f ++ s};
    }
    break :blk all[0..all.len].*;
};

pub const spanish = blk: {
    @setEvalBranchQuota(100_000);
    var rules: []const Rule = &.{
        suffix("s", "", cond.none, adj_or_n, "plural"),
        suffix("es", "", cond.none, adj_or_n, "plural"),
        suffix("ces", "z", cond.none, adj_or_n, "plural"),
        suffix("ases", "ás", cond.none, adj_or_n, "plural"),
        suffix("eses", "és", cond.none, adj_or_n, "plural"),
        suffix("ises", "ís", cond.none, adj_or_n, "plural"),
        suffix("oses", "ós", cond.none, adj_or_n, "plural"),
        suffix("uses", "ús", cond.none, adj_or_n, "plural"),
        suffix("anes", "án", cond.none, adj_or_n, "plural"),
        suffix("enes", "én", cond.none, adj_or_n, "plural"),
        suffix("ines", "ín", cond.none, adj_or_n, "plural"),
        suffix("ones", "ón", cond.none, adj_or_n, "plural"),
        suffix("unes", "ún", cond.none, adj_or_n, "plural"),
        suffix("a", "o", cond.pos_adj, cond.pos_adj, "feminine"),
        suffix("a", "", cond.pos_adj, cond.pos_adj, "feminine"),
        suffix("ana", "án", cond.pos_adj, cond.pos_adj, "feminine"),
        suffix("ona", "ón", cond.pos_adj, cond.pos_adj, "feminine"),
        suffix("ina", "ín", cond.pos_adj, cond.pos_adj, "feminine"),
        suffix("esa", "és", cond.pos_adj, cond.pos_adj, "feminine"),
        suffix("ado", "ar", cond.pos_adj, cond.pos_v, "participle"),
        suffix("ido", "er", cond.pos_adj, cond.pos_v, "participle"),
        suffix("ido", "ir", cond.pos_adj, cond.pos_v, "participle"),
        suffix("arse", "ar", cond.pos_v, cond.pos_v, "reflexive"),
        suffix("erse", "er", cond.pos_v, cond.pos_v, "reflexive"),
        suffix("irse", "ir", cond.pos_v, cond.pos_v, "reflexive"),
        // The adverb is made on the feminine (rápida-mente).
        suffix("mente", "", cond.none, cond.pos_adj, "-mente"),
        // Superlatives: rapid-ísimo is rápido, fácil-ísimo fácil,
        // poqu-ísimo poco, larg-u-ísimo largo. The feminine and plural
        // come off first, by the rules above.
        suffix("ísimo", "o", cond.pos_adj, cond.pos_adj, "-ísimo"),
        suffix("ísimo", "", cond.pos_adj, cond.pos_adj, "-ísimo"),
        suffix("quísimo", "co", cond.pos_adj, cond.pos_adj, "-ísimo"),
        suffix("guísimo", "go", cond.pos_adj, cond.pos_adj, "-ísimo"),
        // Diminutives: perr-ito is perro, cas-ita casa, papel-ito papel,
        // café-cito café, poqu-ito poco, amigu-ito amigo, -illo the
        // same. An adverb takes them too (ahorita).
        suffix("ito", "o", dim_in, dim_out, "diminutive"),
        suffix("ita", "a", dim_in, dim_out, "diminutive"),
        suffix("ito", "", dim_in, dim_out, "diminutive"),
        suffix("cito", "", dim_in, dim_out, "diminutive"),
        suffix("cita", "", dim_in, dim_out, "diminutive"),
        suffix("quito", "co", dim_in, dim_out, "diminutive"),
        suffix("quita", "ca", dim_in, dim_out, "diminutive"),
        suffix("guito", "go", dim_in, dim_out, "diminutive"),
        suffix("guita", "ga", dim_in, dim_out, "diminutive"),
        suffix("illo", "o", dim_in, dim_out, "diminutive"),
        suffix("illa", "a", dim_in, dim_out, "diminutive"),
    };
    for (spanish_clitics) |c| {
        rules = rules ++ &[_]Rule{suffix(c, "", cond.none, cond.pos_v, "attached pronoun")};
    }
    break :blk rules[0..rules.len].*;
};

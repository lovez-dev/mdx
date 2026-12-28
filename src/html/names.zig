//! Shared element and attribute names, including foreign content case adjustments.

const std = @import("std");
const Slice = []const u8;
const Allocator = std.mem.Allocator;

pub const Namespace = enum { html, svg, math };

pub const Attribute = struct {
    name: []const u8,
    value: []const u8,

    /// Namespace of the qualified name after HTML foreign attribute adjustment.
    pub fn namespace(self: Attribute, element: Namespace) ?enum { xml, xmlns, xlink } {
        if (element == .html) return null;
        if (std.mem.eql(u8, self.name, "xmlns") or std.mem.eql(u8, self.name, "xmlns:xlink"))
            return .xmlns;
        if (std.mem.eql(u8, self.name, "xml:lang") or std.mem.eql(u8, self.name, "xml:space"))
            return .xml;
        if (std.mem.startsWith(u8, self.name, "xlink:")) {
            const names = [_][]const u8{
                "actuate",
                "arcrole",
                "href",
                "role",
                "show",
                "title",
                "type",
            };
            for (names) |name| if (std.mem.eql(u8, self.name[6..], name)) return .xlink;
        }
        return null;
    }
};

pub fn lowerName(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    for (bytes) |ch| {
        if (std.ascii.isUpper(ch)) return std.ascii.allocLowerString(arena, bytes);
    }
    return bytes;
}

pub fn adjustedName(arena: Allocator, bytes: Slice, ns: Namespace) !Slice {
    if (ns == .svg) {
        const names = [_]Slice{
            "altGlyph",
            "altGlyphDef",
            "altGlyphItem",
            "animateColor",
            "animateMotion",
            "animateTransform",
            "clipPath",
            "feBlend",
            "feColorMatrix",
            "feComponentTransfer",
            "feComposite",
            "feConvolveMatrix",
            "feDiffuseLighting",
            "feDisplacementMap",
            "feDistantLight",
            "feDropShadow",
            "feFlood",
            "feFuncA",
            "feFuncB",
            "feFuncG",
            "feFuncR",
            "feGaussianBlur",
            "feImage",
            "feMerge",
            "feMergeNode",
            "feMorphology",
            "feOffset",
            "fePointLight",
            "feSpecularLighting",
            "feSpotLight",
            "feTile",
            "feTurbulence",
            "foreignObject",
            "glyphRef",
            "linearGradient",
            "radialGradient",
            "textPath",
        };
        for (names) |name| if (std.ascii.eqlIgnoreCase(name, bytes)) return name;
    }
    return lowerName(arena, bytes);
}

// The HTML tokenizer folds ASCII case first. Restore the names that SVG
// and MathML define with mixed case before exposing the attributes.
pub fn adjustedAttribute(name: Slice, ns: Namespace) Slice {
    if (ns == .math and std.mem.eql(u8, name, "definitionurl")) return "definitionURL";
    if (ns != .svg) return name;
    const names = [_]Slice{
        "attributeName",    "attributeType",       "baseFrequency",       "baseProfile",
        "calcMode",         "clipPathUnits",       "diffuseConstant",     "edgeMode",
        "filterUnits",      "glyphRef",            "gradientTransform",   "gradientUnits",
        "kernelMatrix",     "kernelUnitLength",    "keyPoints",           "keySplines",
        "keyTimes",         "lengthAdjust",        "limitingConeAngle",   "markerHeight",
        "markerUnits",      "markerWidth",         "maskContentUnits",    "maskUnits",
        "numOctaves",       "pathLength",          "patternContentUnits", "patternTransform",
        "patternUnits",     "pointsAtX",           "pointsAtY",           "pointsAtZ",
        "preserveAlpha",    "preserveAspectRatio", "primitiveUnits",      "refX",
        "refY",             "repeatCount",         "repeatDur",           "requiredExtensions",
        "requiredFeatures", "specularConstant",    "specularExponent",    "spreadMethod",
        "startOffset",      "stdDeviation",        "stitchTiles",         "surfaceScale",
        "systemLanguage",   "tableValues",         "targetX",             "targetY",
        "textLength",       "viewBox",             "viewTarget",          "xChannelSelector",
        "yChannelSelector", "zoomAndPan",
    };
    for (names) |candidate| if (std.ascii.eqlIgnoreCase(candidate, name)) return candidate;
    return name;
}

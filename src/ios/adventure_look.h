// The on-screen controls' look: leather in brass rims, a fedora on a compass, parchment tags. All of it is drawn here (Core
// Graphics only, no pictures of anyone's), once each, and kept as images: drawing the controls costs what flat ones do.
#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>
#define LOOK_FONT "Copperplate-Bold"
#define LOOK_CREAM 0.99, 0.91, 0.72
#define LOOK_INK 0.24, 0.13, 0.06
static CGColorRef look_rgb(double r, double g, double b, double a) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB(); CGColorRef c = CGColorCreate(cs, (CGFloat[]){r, g, b, a}); CGColorSpaceRelease(cs);
    return (CGColorRef)CFAutorelease(c);
}
static CGGradientRef look_blend(const CGFloat *rgba, const CGFloat *at, size_t n) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB(); CGGradientRef g = CGGradientCreateWithColorComponents(cs, rgba, at, n); CGColorSpaceRelease(cs);
    return (CGGradientRef)CFAutorelease(g);
}
static CGGradientRef look_brass(void) {
    return look_blend((CGFloat[]){1, 0.91, 0.62, 1, 0.80, 0.58, 0.24, 1, 0.45, 0.28, 0.09, 1, 0.76, 0.55, 0.24, 1}, (CGFloat[]){0, 0.4, 0.78, 1}, 4);
}
static CGRect look_ring(double s, double in) { return CGRectMake(in, in, s - 2 * in, s - 2 * in); }
static void look_rim(CGContextRef c, double s, double out, double in) {   // a brass ring, lit from the top left
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, look_ring(s, out)); CGContextAddEllipseInRect(c, look_ring(s, in)); CGContextEOClip(c);
    CGContextDrawLinearGradient(c, look_brass(), CGPointMake(s * 0.15, s * 0.05), CGPointMake(s * 0.85, s * 0.95), 0);
    CGContextRestoreGState(c);
    CGContextSetStrokeColorWithColor(c, look_rgb(0.12, 0.06, 0.02, 0.8)); CGContextSetLineWidth(c, s * 0.012);
    CGContextStrokeEllipseInRect(c, look_ring(s, out)); CGContextStrokeEllipseInRect(c, look_ring(s, in));
}
// A button (y down, s across): stitched leather, or gold while it is held
static void look_coin(CGContextRef c, double s, bool down) {
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, look_ring(s, s * 0.07)); CGContextClip(c);
    CGGradientRef g = down ? look_blend((CGFloat[]){1, 0.90, 0.55, 0.95, 0.80, 0.55, 0.18, 0.95}, (CGFloat[]){0, 1}, 2)
                           : look_blend((CGFloat[]){0.47, 0.28, 0.15, 0.72, 0.15, 0.08, 0.04, 0.78}, (CGFloat[]){0, 1}, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(s * 0.40, s * 0.34), 0, CGPointMake(s / 2, s / 2), s * 0.46, kCGGradientDrawsAfterEndLocation);
    CGContextRestoreGState(c);
    look_rim(c, s, s * 0.015, s * 0.085);
    double r = s * 0.365, piece = 2 * M_PI * r / 48;
    CGContextSetStrokeColorWithColor(c, down ? look_rgb(LOOK_INK, 0.55) : look_rgb(0.93, 0.76, 0.47, 0.75));
    CGContextSetLineWidth(c, s * 0.018); CGContextSetLineCap(c, kCGLineCapRound); CGContextSetLineDash(c, 0, (CGFloat[]){piece, piece}, 2);
    CGContextStrokeEllipseInRect(c, look_ring(s, s / 2 - r)); CGContextSetLineDash(c, 0, NULL, 0);
}
// Under the stick: a compass
static void look_compass(CGContextRef c, double s) {
    CGContextSetFillColorWithColor(c, look_rgb(0.12, 0.07, 0.03, 0.38)); CGContextFillEllipseInRect(c, look_ring(s, s * 0.03));
    look_rim(c, s, s * 0.01, s * 0.05);
    CGContextSaveGState(c); CGContextTranslateCTM(c, s / 2, s / 2);
    for (int i = 0; i < 48; i++) {   // the degrees
        double a = i * M_PI / 24, r = s * 0.435, l = s * (i % 12 == 0 ? 0 : i % 6 == 0 ? 0.05 : 0.025);
        if (l == 0) continue;
        CGContextMoveToPoint(c, cos(a) * r, sin(a) * r); CGContextAddLineToPoint(c, cos(a) * (r - l), sin(a) * (r - l));
    }
    CGContextSetStrokeColorWithColor(c, look_rgb(LOOK_CREAM, 0.7)); CGContextSetLineWidth(c, s * 0.008); CGContextStrokePath(c);
    for (int k = 0; k < 2; k++) for (int i = 0; i < 4; i++) {   // the rose: the short points under the long ones, a light and a dark half
        CGContextSaveGState(c); CGContextRotateCTM(c, i * M_PI / 2 + (k ? 0 : M_PI / 4));
        double tip = s * (k ? 0.425 : 0.27), w = s * (k ? 0.060 : 0.045);
        for (int h = -1; h <= 1; h += 2) {
            CGContextMoveToPoint(c, 0, 0); CGContextAddLineToPoint(c, h * w, -w); CGContextAddLineToPoint(c, 0, -tip); CGContextClosePath(c);
            CGContextSetFillColorWithColor(c, k && i == 0 ? (h < 0 ? look_rgb(0.86, 0.27, 0.16, 0.9) : look_rgb(0.55, 0.12, 0.07, 0.9))   // north
                                              : h < 0 ? look_rgb(0.93, 0.78, 0.48, 0.75) : look_rgb(0.52, 0.34, 0.14, 0.75));
            CGContextFillPath(c);
        }
        CGContextRestoreGState(c);
    }
    CGContextRestoreGState(c);
}
// The stick: a fedora from above
static void look_hat(CGContextRef c, double s) {
    CGContextSaveGState(c); CGContextTranslateCTM(c, s / 2, s / 2);
    #define OVAL(x, y, w, h) CGRectMake(s * ((x) - (w) / 2), s * ((y) - (h) / 2), s * (w), s * (h))
    CGContextSetShadowWithColor(c, CGSizeMake(0, s * 0.02), s * 0.05, look_rgb(0, 0, 0, 0.6));
    CGContextSetFillColorWithColor(c, look_rgb(0.42, 0.27, 0.15, 1)); CGContextFillEllipseInRect(c, OVAL(0, 0, 0.84, 0.92));   // the brim
    CGContextSetShadowWithColor(c, CGSizeZero, 0, NULL);
    CGContextSaveGState(c); CGContextAddEllipseInRect(c, OVAL(0, 0, 0.84, 0.92)); CGContextClip(c);
    CGContextDrawRadialGradient(c, look_blend((CGFloat[]){0.36, 0.22, 0.12, 1, 0.60, 0.41, 0.24, 1, 0.40, 0.25, 0.13, 1}, (CGFloat[]){0.45, 0.85, 1}, 3),
                                CGPointZero, 0, CGPointZero, s * 0.46, kCGGradientDrawsAfterEndLocation);
    CGContextRestoreGState(c);
    CGContextSetStrokeColorWithColor(c, look_rgb(0.20, 0.11, 0.05, 1)); CGContextSetLineWidth(c, s * 0.018); CGContextStrokeEllipseInRect(c, OVAL(0, 0, 0.84, 0.92));
    CGContextSetFillColorWithColor(c, look_rgb(0.13, 0.07, 0.04, 1)); CGContextFillEllipseInRect(c, OVAL(0, 0, 0.52, 0.64));   // the band
    CGContextSaveGState(c); CGContextAddEllipseInRect(c, OVAL(0, 0, 0.44, 0.56)); CGContextClip(c);   // the crown
    CGContextDrawRadialGradient(c, look_blend((CGFloat[]){0.68, 0.48, 0.29, 1, 0.38, 0.23, 0.12, 1}, (CGFloat[]){0, 1}, 2),
                                CGPointMake(-s * 0.07, -s * 0.10), 0, CGPointZero, s * 0.30, kCGGradientDrawsAfterEndLocation);
    CGContextRestoreGState(c);
    CGContextSetLineCap(c, kCGLineCapRound); CGContextSetStrokeColorWithColor(c, look_rgb(0.20, 0.11, 0.05, 0.85));   // its crease and pinches
    CGContextSetLineWidth(c, s * 0.045); CGContextMoveToPoint(c, 0, -s * 0.19); CGContextAddLineToPoint(c, 0, s * 0.14); CGContextStrokePath(c);
    CGContextSetLineWidth(c, s * 0.03);
    for (int h = -1; h <= 1; h += 2) { CGContextMoveToPoint(c, h * s * 0.12, -s * 0.18); CGContextAddQuadCurveToPoint(c, h * s * 0.075, -s * 0.12, h * s * 0.10, -s * 0.05); }
    CGContextStrokePath(c);
    #undef OVAL
    CGContextRestoreGState(c);
}
// A row button, w x h, stretched in the middle: a parchment tag, or a gold plate while it is on
static void look_tag(CGContextRef c, double w, double h, bool on) {
    double cut = h * 0.20, in = 1.5;   // (cut corners)
    CGMutablePathRef p = CGPathCreateMutable();
    double x0 = in, y0 = in, x1 = w - in, y1 = h - in;
    CGPathMoveToPoint(p, NULL, x0 + cut, y0); CGPathAddLineToPoint(p, NULL, x1 - cut, y0); CGPathAddQuadCurveToPoint(p, NULL, x1 - cut, y0 + cut, x1, y0 + cut);
    CGPathAddLineToPoint(p, NULL, x1, y1 - cut); CGPathAddQuadCurveToPoint(p, NULL, x1 - cut, y1 - cut, x1 - cut, y1);
    CGPathAddLineToPoint(p, NULL, x0 + cut, y1); CGPathAddQuadCurveToPoint(p, NULL, x0 + cut, y1 - cut, x0, y1 - cut);
    CGPathAddLineToPoint(p, NULL, x0, y0 + cut); CGPathAddQuadCurveToPoint(p, NULL, x0 + cut, y0 + cut, x0 + cut, y0); CGPathCloseSubpath(p);
    CGContextSaveGState(c); CGContextAddPath(c, p); CGContextClip(c);
    CGGradientRef g = on ? look_blend((CGFloat[]){1, 0.88, 0.50, 0.97, 0.79, 0.54, 0.17, 0.97}, (CGFloat[]){0, 1}, 2)
                         : look_blend((CGFloat[]){0.91, 0.82, 0.62, 0.90, 0.72, 0.58, 0.37, 0.90}, (CGFloat[]){0, 1}, 2);
    CGContextDrawLinearGradient(c, g, CGPointZero, CGPointMake(0, h), 0);
    CGContextRestoreGState(c);
    CGContextAddPath(c, p); CGContextSetStrokeColorWithColor(c, look_rgb(0.34, 0.19, 0.08, 1)); CGContextSetLineWidth(c, 2); CGContextStrokePath(c);
    CGPathRelease(p);
}

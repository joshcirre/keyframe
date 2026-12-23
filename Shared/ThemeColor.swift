import SwiftUI

/// Opaque theme swatches. The same values drive SwiftUI and contrast checks.
struct ThemeColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }

    /// Author swatches in OKLCH. Reduce chroma at a fixed lightness and hue
    /// until all three primaries fit sRGB, including on non-P3 displays.
    init(_ lightness: Double, _ chroma: Double, _ hue: Double) {
        let radians = hue * .pi / 180
        let u = cos(radians), v = sin(radians)
        func linearRGB(_ c: Double) -> SIMD3<Double> {
            let a = c * u, b = c * v
            func cube(_ x: Double) -> Double { x * x * x }
            let l = cube(lightness + 0.3963377774 * a + 0.2158037573 * b)
            let m = cube(lightness - 0.1055613458 * a - 0.0638541728 * b)
            let s = cube(lightness - 0.0894841775 * a - 1.2914855480 * b)
            return SIMD3(4.0767416621*l - 3.3077115913*m + 0.2309699292*s,
                         -1.2684380046*l + 2.6097574011*m - 0.3413193965*s,
                         -0.0041960863*l - 0.7034186147*m + 1.7076147010*s)
        }
        var rgb = linearRGB(chroma)
        if rgb.min() < 0 || rgb.max() > 1 {
            var lower = 0.0, upper = chroma
            for _ in 0..<12 {
                let mid = (lower + upper) / 2
                let trial = linearRGB(mid)
                if trial.min() >= 0 && trial.max() <= 1 { lower = mid } else { upper = mid }
            }
            rgb = linearRGB(lower)
        }
        func encode(_ x: Double) -> Double {
            x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        self.init(red: encode(rgb.x), green: encode(rgb.y), blue: encode(rgb.z))
    }

    /// Resolve subtle panel tints up front so their final backgrounds are
    /// available to the same contrast checks as solid keys.
    func tinted(with ink: ThemeColor, amount: Double) -> ThemeColor {
        .init(red: red + (ink.red - red) * amount,
              green: green + (ink.green - green) * amount,
              blue: blue + (ink.blue - blue) * amount)
    }

    private var linear: SIMD3<Double> {
        func decode(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return SIMD3(decode(red), decode(green), decode(blue))
    }

    var luminance: Double {
        let rgb = linear
        return 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
    }

    func contrast(with background: ThemeColor) -> Double {
        let a = luminance, b = background.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Find the smallest lightness change that clears the least favorable
    /// surface. A panel family always lies on one side of the luminance scale.
    func readable(on surface: ThemeColor, ratio: Double = 4.65) -> ThemeColor {
        guard contrast(with: surface) < ratio else { return self }
        let x = linear
        let l = cbrt(0.4122214708*x.x + 0.5363325363*x.y + 0.0514459929*x.z)
        let m = cbrt(0.2119034982*x.x + 0.6806995451*x.y + 0.1073969566*x.z)
        let s = cbrt(0.0883024619*x.x + 0.2817188376*x.y + 0.6299787005*x.z)
        let a = 1.9779984951*l - 2.4285922050*m + 0.4505937099*s
        let b = 0.0259040371*l + 0.7827717662*m - 0.8086757660*s
        let chroma = hypot(a, b), hue = atan2(b, a) * 180 / .pi
        var near = 0.2104542553*l + 0.7936177850*m - 0.0040720468*s
        var far = surface.luminance < 0.179 ? 1.0 : 0.0
        for _ in 0..<12 {
            let middle = (near + far) * 0.5
            if ThemeColor(middle, chroma, hue).contrast(with: surface) < ratio {
                near = middle
            } else {
                far = middle
            }
        }
        return ThemeColor(far, chroma, hue)
    }

    /// For the face of a key, keep the chosen fill. Prefer the theme's
    /// existing inks before falling back to pure black or white.
    func label(dark: ThemeColor, light: ThemeColor) -> ThemeColor {
        if contrast(with: dark) >= 4.6 { return dark }
        if contrast(with: light) >= 4.6 { return light }
        return luminance < 0.179 ? ThemeColor(1, 0, 0) : ThemeColor(0, 0, 0)
    }
}

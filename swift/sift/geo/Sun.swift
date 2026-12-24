import Foundation

public struct SunPosition: Equatable, Sendable {
    /// Degrees from the true north in clockwise.
    public let azimuth: Double
    /// Degrees from the horizon. The refraction of the atmosphere is included.
    public let altitude: Double

    /// Calculates by the equations of NOAA. The error is less than 0.1 degrees in this century.
    /// https://gml.noaa.gov/grad/solcalc/calcdetails.html
    public init(at time: Date, latitude: Double, longitude: Double) {
        let days = time.timeIntervalSince1970 / 86400
        let century = (days + 2440587.5 - 2451545) / 36525
        let meanLongitude = (280.46646 + century * (36000.76983 + century * 0.0003032)).truncatingRemainder(dividingBy: 360)
        let meanAnomaly = 357.52911 + century * (35999.05029 - 0.0001537 * century)
        let eccentricity = 0.016708634 - century * (0.000042037 + 0.0000001267 * century)
        let center =
            sin(radians(meanAnomaly)) * (1.914602 - century * (0.004817 + 0.000014 * century))
            + sin(radians(2 * meanAnomaly)) * (0.019993 - 0.000101 * century) + sin(radians(3 * meanAnomaly)) * 0.000289
        let omega = radians(125.04 - 1934.136 * century)
        let apparentLongitude = radians(meanLongitude + center - 0.00569 - 0.00478 * sin(omega))
        let meanObliquity = 23 + (26 + (21.448 - century * (46.815 + century * (0.00059 - century * 0.001813))) / 60) / 60
        let obliquity = radians(meanObliquity + 0.00256 * cos(omega))
        let declination = asin(sin(obliquity) * sin(apparentLongitude))

        let y = pow(tan(obliquity / 2), 2)
        let l0 = radians(meanLongitude)
        let m = radians(meanAnomaly)
        let equationOfTime =
            4
            * degrees(
                y * sin(2 * l0) - 2 * eccentricity * sin(m) + 4 * eccentricity * y * sin(m) * cos(2 * l0) - 0.5 * y * y * sin(4 * l0)
                    - 1.25 * eccentricity * eccentricity * sin(2 * m))
        let minutes = (days - days.rounded(.down)) * 1440
        let solarTime = minutes + equationOfTime + 4 * longitude
        let hourAngle = radians(solarTime / 4 - 180)

        let phi = radians(latitude)
        let sinAltitude = sin(phi) * sin(declination) + cos(phi) * cos(declination) * cos(hourAngle)
        let geometricAltitude = degrees(asin(max(-1, min(1, sinAltitude))))
        let angle = degrees(atan2(sin(hourAngle), cos(hourAngle) * sin(phi) - tan(declination) * cos(phi)))
        azimuth = (angle + 540).truncatingRemainder(dividingBy: 360)
        altitude = geometricAltitude + Self.refraction(geometricAltitude)
    }

    private static func refraction(_ altitude: Double) -> Double {
        let t = tan(radians(altitude))
        switch altitude {
        case 85...:
            return 0
        case 5...:
            return (58.1 / t - 0.07 / pow(t, 3) + 0.000086 / pow(t, 5)) / 3600
        case (-0.575)...:
            return (1735 + altitude * (-518.2 + altitude * (103.4 + altitude * (-12.79 + altitude * 0.711)))) / 3600
        default:
            return -20.772 / t / 3600
        }
    }
}

private func radians(_ degrees: Double) -> Double {
    degrees * .pi / 180
}

private func degrees(_ radians: Double) -> Double {
    radians * 180 / .pi
}

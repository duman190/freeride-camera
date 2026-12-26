import CoreLocation
import Foundation

struct WeatherReport: Codable, Equatable {
    var temperatureF: Int
    var symbol: String
    var condition: String
    /// For example `10" snow overnight`; nil when no snow worth mentioning fell or is coming.
    var snow: String?
}

/// Open-Meteo forecast client. It needs no account or key.
enum WeatherService {
    static func fetch(at coordinate: CLLocationCoordinate2D) async throws -> WeatherReport {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            // Two decimals is about a kilometre: enough for weather, without sharing an exact position.
            .init(name: "latitude", value: String(format: "%.2f", coordinate.latitude)),
            .init(name: "longitude", value: String(format: "%.2f", coordinate.longitude)),
            .init(name: "current", value: "temperature_2m,weather_code,is_day"),
            .init(name: "hourly", value: "snowfall"),
            .init(name: "past_days", value: "1"),
            .init(name: "forecast_days", value: "2"),
            .init(name: "timezone", value: "auto"),
            .init(name: "temperature_unit", value: "fahrenheit"),
            .init(name: "precipitation_unit", value: "inch"),
        ]
        let (data, response) = try await URLSession.shared.data(
            for: URLRequest(url: components.url!, timeoutInterval: 20))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try report(from: data)
    }

    static func report(from data: Data) throws -> WeatherReport {
        struct Answer: Decodable {
            struct Current: Decodable {
                let time: String
                let temperature_2m: Double
                let weather_code: Int
                let is_day: Int
            }
            struct Hourly: Decodable { let time: [String]; let snowfall: [Double?] }
            let current: Current
            let hourly: Hourly
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        let (symbol, condition) = appearance(code: answer.current.weather_code, isDay: answer.current.is_day == 1)
        return WeatherReport(
            temperatureF: Int(answer.current.temperature_2m.rounded()), symbol: symbol, condition: condition,
            snow: snowSummary(now: answer.current.time, times: answer.hourly.time, snowfall: answer.hourly.snowfall))
    }

    /// Nights run from 4 pm (lifts close) to 9 am (lifts open), resort time. Until 4 pm the snow that fell
    /// last night comes first; otherwise the coming night's forecast is shown.
    /// Times are local ISO strings such as `2026-12-25T16:00`, each covering the hour before it.
    static func snowSummary(now: String, times: [String], snowfall: [Double?]) -> String? {
        let today = String(now.prefix(10))
        let days = Array(Set(times.map { String($0.prefix(10)) })).sorted()
        guard let index = days.firstIndex(of: today) else { return nil }

        func night(endingOn end: Int) -> String? {
            guard days.indices.contains(end), days.indices.contains(end - 1) else { return nil }
            let from = days[end - 1] + "T16:00", to = days[end] + "T09:00"
            let inches = zip(times, snowfall).reduce(0.0) { sum, hour in
                hour.0 > from && hour.0 <= to ? sum + (hour.1 ?? 0) : sum
            }
            return inches >= 0.5 ? "\(Int(inches.rounded()))\"" : nil
        }

        if now < today + "T16:00", let fell = night(endingOn: index) { return fell + " snow overnight" }
        return night(endingOn: index + 1).map { $0 + " snow tonight" }
    }

    /// WMO weather codes to SF Symbols.
    static func appearance(code: Int, isDay: Bool) -> (symbol: String, condition: String) {
        switch code {
        case 0, 1: return isDay ? ("sun.max.fill", "Sunny") : ("moon.stars.fill", "Clear")
        case 2: return (isDay ? "cloud.sun.fill" : "cloud.moon.fill", "Partly cloudy")
        case 3: return ("cloud.fill", "Cloudy")
        case 45, 48: return ("cloud.fog.fill", "Fog")
        case 56, 57, 66, 67: return ("cloud.sleet.fill", "Freezing rain")
        case 51...65, 80...82: return ("cloud.rain.fill", "Rain")
        case 71...77, 85, 86: return ("cloud.snow.fill", "Snowing")
        case 95...99: return ("cloud.bolt.fill", "Thunderstorm")
        default: return ("cloud.fill", "Cloudy")
        }
    }
}

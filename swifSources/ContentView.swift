import SwiftUI
import CoreLocation
import CoreMotion
import MapKit
import AVFoundation
import Charts
import WidgetKit

enum RideMode: String, CaseIterable, Identifiable {
    case eco = "ECO"
    case sport = "SPORT"
    case race = "RACE"
    var id: String { rawValue }

    var whPerKm: Double {
        switch self {
        case .eco: return 16.0
        case .sport: return 22.0
        case .race: return 31.0
        }
    }

    var currentScale: Double {
        switch self {
        case .eco: return 0.55
        case .sport: return 0.85
        case .race: return 1.15
        }
    }
}

struct TelemetrySample: Identifiable {
    let id = UUID()
    let time: Date
    let speed: Double
    let voltage: Double
    let current: Double
}

final class ScooterTelemetryManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    private let motionManager = CMMotionManager()
    private var tickTimer: Timer?
    private var lastTickDate = Date()
    private var lastLocation: CLLocation?
    private var lastSpeedKmh: Double = 0

    let batteryCapacityWh: Double = 1200.0
    let minVoltage: Double = 48.0
    let maxVoltage: Double = 67.2

    @AppStorage("odo_km") var odoKm: Double = 0
    @AppStorage("app_pin_code") var savedPin: String = "1234"
    @AppStorage("pin_mode_enabled") var pinModeEnabled: Bool = false

    @Published var isLocked = false
    @Published var speedKmh: Double = 0
    @Published var maxSpeedKmh: Double = 0
    @Published var isRecording = false
    @Published var routeCoordinates: [CLLocationCoordinate2D] = []
    @Published var mapPosition: MapCameraPosition = .userLocation(fallback: .automatic)

    @Published var stopDuration: TimeInterval = 0
    @Published var selectedMode: RideMode = .sport
    @Published var isHeadlightOn = false

    let speedTargets = [10, 20, 30, 40, 50, 60, 70]
    @Published var sprintTimes: [Int: TimeInterval] = [:]
    @Published var bestSprintTimes: [Int: TimeInterval] = [:]
    private var sprintStartDate: Date?

    @Published var restVoltage: Double = 65.4
    @Published var liveVoltage: Double = 65.4
    @Published var liveCurrent: Double = 0.0
    @Published var samples: [TelemetrySample] = []

    @Published var pitchDegrees: Double = 0
    private var basePitchDegrees: Double = 0
    @Published var isWheelieActive = false
    @Published var currentWheelieDuration: TimeInterval = 0
    @Published var bestWheelieDuration: TimeInterval = 0
    @Published var wheelieCount = 0
    private var wheelieStartDate: Date?
    private let wheelieThresholdDegrees: Double = 14.0

    var batteryPercent: Int {
        let ratio = (restVoltage - minVoltage) / (maxVoltage - minVoltage)
        return Int(min(100, max(0, (ratio * 100).rounded())))
    }

    var estimatedRangeKm: Double {
        let remainingWh = batteryCapacityWh * (Double(batteryPercent) / 100.0)
        return remainingWh / selectedMode.whPerKm
    }

    var batteryHealthNote: String {
        if restVoltage >= 64.0 { return "Високий заряд — не тримай довго на 100%" }
        if restVoltage >= 54.0 { return "Оптимальний робочий діапазон" }
        return "Низький заряд — можлива просадка під газом"
    }

    override init() {
        super.init()
        isLocked = pinModeEnabled
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .otherNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()
        startMotionUpdates()
        syncWidgetSnapshot()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.handleTick()
        }
    }

    func toggleRecording() {
        isRecording.toggle()
        if isRecording {
            routeCoordinates.removeAll()
            stopDuration = 0
            maxSpeedKmh = 0
            resetSprintTimer()
            currentWheelieDuration = 0
            wheelieStartDate = nil
            isWheelieActive = false
            lastTickDate = Date()
            locationManager.allowsBackgroundLocationUpdates = true
        } else {
            locationManager.allowsBackgroundLocationUpdates = false
        }
    }

    func resetSprintTimer() {
        sprintTimes.removeAll()
        sprintStartDate = nil
    }

    func resetBetaOdo() {
        odoKm = 0
        syncWidgetSnapshot()
    }

    func calibrateWheelieZero() {
        basePitchDegrees = pitchDegrees + basePitchDegrees
    }

    func toggleHeadlight() {
        isHeadlightOn.toggle()
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = isHeadlightOn ? .on : .off
            device.unlockForConfiguration()
        } catch {
            isHeadlightOn = false
        }
    }

    private func handleTick() {
        let now = Date()
        let delta = now.timeIntervalSince(lastTickDate)
        lastTickDate = now

        if isRecording && speedKmh < 1.5 {
            stopDuration += delta
        }

        if isWheelieActive, let start = wheelieStartDate {
            currentWheelieDuration = now.timeIntervalSince(start)
            if currentWheelieDuration > bestWheelieDuration {
                bestWheelieDuration = currentWheelieDuration
            }
        }

        let accel = max(0, (speedKmh - lastSpeedKmh) / max(0.1, delta))
        lastSpeedKmh = speedKmh
        let baseCurrent = speedKmh > 1.0 ? (speedKmh * 0.36 + accel * 4.2) * selectedMode.currentScale : 0.0
        liveCurrent = min(42.0, max(0.0, baseCurrent))
        let sag = liveCurrent * 0.095
        liveVoltage = max(minVoltage - 2.0, restVoltage - sag)

        samples.append(TelemetrySample(time: now, speed: speedKmh, voltage: liveVoltage, current: liveCurrent))
        if samples.count > 120 {
            samples.removeFirst(samples.count - 120)
        }
        syncWidgetSnapshot()
    }

    private func syncWidgetSnapshot() {
        let defaults = UserDefaults.standard
        defaults.set(speedKmh, forKey: "widget_speed")
        defaults.set(batteryPercent, forKey: "widget_battery")
        defaults.set(estimatedRangeKm, forKey: "widget_range")
        defaults.set(odoKm, forKey: "widget_odo")
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 0.05
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let rawDeg = motion.attitude.pitch * 180.0 / .pi
            let relativeDeg = rawDeg - self.basePitchDegrees
            self.pitchDegrees = relativeDeg

            let wheelieNow = abs(relativeDeg) >= self.wheelieThresholdDegrees && self.speedKmh >= 5.0
            if wheelieNow && !self.isWheelieActive {
                self.isWheelieActive = true
                self.wheelieStartDate = Date()
                if self.isRecording {
                    self.wheelieCount += 1
                }
            } else if !wheelieNow && self.isWheelieActive {
                self.isWheelieActive = false
                self.wheelieStartDate = nil
                self.currentWheelieDuration = 0
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 25 else { return }

        let currentSpeed = max(0, loc.speed * 3.6)
        DispatchQueue.main.async {
            if let prev = self.lastLocation {
                let meters = loc.distance(from: prev)
                if meters > 1.0 && meters < 120.0 {
                    let km = meters / 1000.0
                    self.odoKm += km
                    let usedVolts = (km * self.selectedMode.whPerKm / self.batteryCapacityWh) * (self.maxVoltage - self.minVoltage)
                    self.restVoltage = max(self.minVoltage, self.restVoltage - usedVolts)
                }
            }
            self.lastLocation = loc

            self.speedKmh = currentSpeed
            if currentSpeed > self.maxSpeedKmh {
                self.maxSpeedKmh = currentSpeed
            }

            if currentSpeed >= 1.0 && self.sprintStartDate == nil {
                self.sprintStartDate = loc.timestamp
            }
            if let start = self.sprintStartDate {
                let elapsed = max(0, loc.timestamp.timeIntervalSince(start))
                for target in self.speedTargets where currentSpeed >= Double(target) && self.sprintTimes[target] == nil {
                    self.sprintTimes[target] = elapsed
                    if let best = self.bestSprintTimes[target] {
                        if elapsed < best { self.bestSprintTimes[target] = elapsed }
                    } else {
                        self.bestSprintTimes[target] = elapsed
                    }
                }
            }

            if self.isRecording {
                self.routeCoordinates.append(loc.coordinate)
                self.mapPosition = .region(
                    MKCoordinateRegion(
                        center: loc.coordinate,
                        span: MKCoordinateSpan(latitudeDelta: 0.005, longitudeDelta: 0.005)
                    )
                )
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var telemetry = ScooterTelemetryManager()
    @State private var pinInput = ""
    @State private var showOdoConfirm = false

    var body: some View {
        ZStack {
            NavigationStack { 
ScrollView {
VStack(spacing: 16) {
VStack(spacing: 4) {
Text(String(format: "%.0f", telemetry.speedKmh))
.font(.system(size: 72, weight: .bold, design: .rounded))
.monospacedDigit()
Text("км/год  •  Макс: (Int(telemetry.maxSpeedKmh))  •  ODO: (String(format: "%.1f", telemetry.odoKm)) км")
.font(.caption)
.foregroundStyle(.secondary)
}
.frame(maxWidth: .infinity)
.padding()
.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
Picker("Режим", selection: $telemetry.selectedMode) {
ForEach(RideMode.allCases) { mode in
Text(mode.rawValue).tag(mode)
}
}
.pickerStyle(.segmented)
HStack(spacing: 10) {
Button {
telemetry.toggleRecording()
} label: {
Label(telemetry.isRecording ? "Стоп" : "Старт", systemImage: telemetry.isRecording ? "stop.circle.fill" : "record.circle")
.frame(maxWidth: .infinity)
}
.buttonStyle(.borderedProminent)
.tint(telemetry.isRecording ? .red : .green)
Button {
telemetry.toggleHeadlight()
} label: {
Label(telemetry.isHeadlightOn ? "Фара ON" : "Фара OFF", systemImage: telemetry.isHeadlightOn ? "lightbulb.fill" : "lightbulb")
.frame(maxWidth: .infinity)
}
.buttonStyle(.borderedProminent)
.tint(telemetry.isHeadlightOn ? .yellow : .gray)
Button {
telemetry.isLocked = true
} label: {
Image(systemName: "lock.fill")
}
.buttonStyle(.bordered)
}
VStack(alignment: .leading, spacing: 8) {
HStack {
Text("Батарея 60V 20Ah (оцінка)")
.font(.headline)
Spacer()
Text("(telemetry.batteryPercent)%")
.font(.headline.monospacedDigit())
.foregroundStyle(telemetry.batteryPercent > 25 ? .green : .red)
}
Text(String(format: "Запас ходу: ~%.1f км  •  %.1f V  •  %.1f A", telemetry.estimatedRangeKm, telemetry.liveVoltage, telemetry.liveCurrent))
.font(.subheadline.monospacedDigit())
Slider(value: $telemetry.restVoltage, in: 48.0...67.2, step: 0.1)
Text(telemetry.batteryHealthNote)
.font(.caption)
.foregroundStyle(.secondary)
}
.padding()
.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
VStack(alignment: .leading, spacing: 10) {
Text("Графіки в реальному часі")
.font(.headline)
Text("Швидкість (км/год)")
.font(.caption)
.foregroundStyle(.secondary)
Chart(telemetry.samples) { item in
LineMark(x: .value("Час", item.time), y: .value("км/год", item.speed))
.foregroundStyle(.blue)
}
.frame(height: 85)
Text("Напруга (V, розрахункова)")
.font(.caption)
.foregroundStyle(.secondary)
Chart(telemetry.samples) { item in
LineMark(x: .value("Час", item.time), y: .value("V", item.voltage))
.foregroundStyle(.green)
}
.chartYScale(domain: 46...68)
.frame(height: 85)
Text("Струм (A, розрахунковий)")
.font(.caption)
.foregroundStyle(.secondary)
Chart(telemetry.samples) { item in
LineMark(x: .value("Час", item.time), y: .value("A", item.current))
.foregroundStyle(.orange)
}
.frame(height: 85)
}
.padding()
.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
Map(position: $telemetry.mapPosition) {
UserAnnotation()
if telemetry.routeCoordinates.count > 1 {
MapPolyline(coordinates: telemetry.routeCoordinates)
.stroke(.blue, lineWidth: 5)
}
}
.frame(height: 190)
.clipShape(RoundedRectangle(cornerRadius: 16))
HStack {
VStack(alignment: .leading) {
Text("Час зупинок")
.font(.caption)
.foregroundStyle(.secondary)
Text(formatDuration(telemetry.stopDuration))
.font(.title3.bold())
.monospacedDigit()
}
Spacer()
VStack(alignment: .trailing) {
Text("Віллі ((telemetry.wheelieCount)) • Кут (Int(telemetry.pitchDegrees))°")
.font(.caption)
.foregroundStyle(telemetry.isWheelieActive ? .orange : .secondary)
Text(String(format: "%.1f с | Рекорд: %.1f с", telemetry.currentWheelieDuration, telemetry.bestWheelieDuration))
.font(.subheadline.bold())
.monospacedDigit()
}
}
.padding()
.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
Button("Калібрувати кут віллі (0°)") {
telemetry.calibrateWheelieZero()
}
.buttonStyle(.bordered)
.frame(maxWidth: .infinity)
VStack(alignment: .leading, spacing: 10) {
HStack {
Text("Speed Drag (від 1 км/год)")
.font(.headline)
Spacer()
Button("Скинути") {
telemetry.resetSprintTimer()
}
.font(.subheadline)
}
ForEach(telemetry.speedTargets, id: .self) { target in
HStack {
Text("1 → (target) км/год")
.font(.body.monospacedDigit())
Spacer()
if let time = telemetry.sprintTimes[target] {
Text(String(format: "%.2f с", time))
.font(.body.bold().monospacedDigit())
.foregroundStyle(.green)
} else {
Text("—")
.foregroundStyle(.secondary)
}
if let best = telemetry.bestSprintTimes[target] {
Text(String(format: "(PB %.2f)", best))
.font(.caption.monospacedDigit())
.foregroundStyle(.secondary)
}
}
Divider()
}
}
.padding()
.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
VStack(alignment: .leading, spacing: 10) {
Text("Безпека та BETA")
.font(.headline)
Toggle("Блокувати при запуску (PIN Mode)", isOn: $telemetry.pinModeEnabled)
HStack {
Text("PIN-код:")
TextField("1234", text: $telemetry.savedPin)
.keyboardType(.numberPad)
.textFieldStyle(.roundedBorder)
}
Button("BETA: Скинути ODO ((String(format: "%.1f", telemetry.odoKm)) км)", role: .destructive) {
showOdoConfirm = true
}
.buttonStyle(.bordered)
.frame(maxWidth: .infinity)
}
.padding()
.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
}
.padding()
}
.navigationTitle("KuKirin G4")
.confirmationDialog("Скинути локальний ODO застосунку?", isPresented: $showOdoConfirm, titleVisibility: .visible) {
Button("Скинути на 0.0 км", role: .destructive) {
telemetry.resetBetaOdo()
}
}
}
if telemetry.isLocked {
VStack(spacing: 14) {
Image(systemName: "lock.shield.fill")
.font(.system(size: 48))
.foregroundStyle(.orange)
Text("PIN Mode")
.font(.title2.bold())
SecureField("Введи PIN", text: $pinInput)
.keyboardType(.numberPad)
.multilineTextAlignment(.center)
.textFieldStyle(.roundedBorder)
.frame(width: 180)
Button("Розблокувати") {
if pinInput == telemetry.savedPin {
telemetry.isLocked = false
pinInput = ""
}
}
.buttonStyle(.borderedProminent)
}
.frame(maxWidth: .infinity, maxHeight: .infinity)
.background(.ultraThinMaterial)
}
}
}
private func formatDuration(_ seconds: TimeInterval) -> String {
let total = Int(seconds)
return String(format: "%02d:%02d", total / 60, total % 60)
}
}

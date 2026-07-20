/// Copyright 2026 Google LLC. All rights reserved.
///
///
/// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this
/// file except in compliance with the License. You may obtain a copy of the License at
///
///     http://www.apache.org/licenses/LICENSE-2.0
///
/// Unless required by applicable law or agreed to in writing, software distributed under
/// the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF
/// ANY KIND, either express or implied. See the License for the specific language governing
/// permissions and limitations under the License.
///
///  Created by Adam Rush on 20/07/2026.

import GoogleNavigation
import UIKit

/// Reproduces a marker texture pool defect, using the **Navigation SDK's** map renderer.
///
/// This is a port of the identical sample in the GoogleMaps demo target. It is deliberately kept
/// byte-for-byte identical in its marker/churn/counter logic; the only differences are that it
/// `import`s `GoogleNavigation` (so `GMSMapView` and the marker types come from the Navigation
/// SDK's bundled renderer rather than the plain Maps SDK) and that the map view is created the way
/// the navigation demos create it — with navigation enabled, but no active turn-by-turn session.
/// The A/B between the two targets — same load, same code, differing only in which SDK provides
/// the renderer — is the point.
///
/// The defect: assigning a `GMSMarker.icon` a fresh `UIImage` instance appears to upload a new
/// marker texture into a bounded, shared pool, keyed on the image's instance identity. The pool is
/// bounded by **pixel area, not instance count** (device testing found thousands of small-icon
/// uploads survive, whereas far fewer large @3x label uploads exhaust it). Once exhausted, markers
/// render partially cut off, then disappear entirely, and never recover for the lifetime of the
/// map view — with no error surfaced through any API, delegate, or console log.
///
/// So the main payload is a wide, two-line address-style label per stop, rendered at the display's
/// native (uncapped) scale; a small numbered pin rides alongside as a secondary marker. It drives
/// the churn two ways:
/// - **Naturally**, by re-rasterizing every icon as a fresh instance whenever the camera settles
///   at a new integer zoom level — mirroring an app with zoom-dependent icons.
/// - **Deterministically**, via the "Churn ×N" button. A tap alternates re-rasterization passes
///   with programmatic zoom-out/zoom-in animations, because production corruption always involved
///   zoom cycling while uploads landed. A long-press runs the same passes without the camera
///   motion, for an A/B comparison.
///
/// The "Reuse: OFF/ON" button toggles the client-side workaround: when reuse is on, one long-lived
/// `UIImage` instance is cached per distinct appearance (pins and labels alike) and handed back on
/// every assignment, so no new textures are uploaded and the corruption never appears. The counter
/// reports both the cumulative number of `UIImage` instances rasterized and the cumulative
/// rasterized megapixels — pixel volume being the metric believed to matter.
///
/// Note: the corruption is a GPU-side (Metal) rendering failure and reproduces on physical
/// devices; the iOS Simulator's renderer is not evidence either way.
class MarkerTextureChurnViewController: UIViewController {

  // MARK: - Configuration

  /// Number of stops. Each stop contributes a wide label marker and a numbered pin marker, so
  /// the live marker set is twice this. Production saw corruption at up to ~100 stops.
  private let stopCount = 100

  /// Number of full re-rasterization passes the "Churn ×N" button performs.
  private let churnCycles = 50

  /// Base camera zoom; the churn animation cycles between this and `baseZoom - zoomSwing`.
  private let baseZoom: Float = 12
  private let zoomSwing: Float = 3

  /// A bounded palette of appearances. Each churn pass and each zoom level rotates a stop
  /// through this palette, so the set of *distinct* appearances stays finite — which is exactly
  /// why the identity-caching workaround (Reuse: ON) is able to bound uploads.
  private let palette: [UIColor] = [
    .systemRed, .systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemTeal,
  ]

  // MARK: - State

  /// Cumulative count of `UIImage` instances rasterized this session — i.e. texture uploads
  /// provoked.
  private var imageCreationCount = 0

  /// Cumulative rasterized pixels (width × height × scale²) across every image created. Shown in
  /// megapixels; this is the load metric believed to drive pool exhaustion.
  private var rasterizedPixels: Double = 0

  /// When true, a single `UIImage` instance is cached per appearance and reused, so repeat
  /// assignments upload no new textures. This is the client-side workaround.
  private var reuseInstances = false

  /// Identity cache used only when `reuseInstances` is true: appearance key -> one instance.
  private var iconCache: [String: UIImage] = [:]

  /// Advanced by each churn pass; rotates every marker's appearance through `palette`.
  private var churnGeneration = 0

  /// The most recent settled integer zoom level, used to detect zoom crossings.
  private var lastZoomBucket = 0

  /// True while a programmatic churn is running, so the idle-camera path doesn't double-drive it.
  private var isChurning = false

  private var stops: [(pin: GMSMarker, label: GMSMarker)] = []
  private var churnTimer: Timer?

  // MARK: - Views

  private lazy var mapView: GMSMapView = {
    // Created the way the navigation demos create their map: navigation enabled, but this sample
    // never starts a turn-by-turn session (no destinations, no guidance). Production corruption
    // occurred on the ordinary route map, and the terms dialog is already shown by
    // SampleListViewController before any sample opens, so navigation is available here.
    let mapView = GMSMapView()
    mapView.camera = GMSCameraPosition(
      latitude: .newYorkLatitude, longitude: .newYorkLongitude, zoom: baseZoom)
    mapView.isNavigationEnabled = true
    mapView.translatesAutoresizingMaskIntoConstraints = false
    return mapView
  }()

  private lazy var counterLabel: UILabel = {
    let label = UILabel()
    label.translatesAutoresizingMaskIntoConstraints = false
    label.numberOfLines = 0
    label.textColor = .white
    label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    label.backgroundColor = UIColor.black.withAlphaComponent(0.6)
    label.textAlignment = .center
    return label
  }()

  private lazy var churnButton: UIBarButtonItem = {
    let button = UIButton(type: .system)
    button.setTitle("Churn ×\(churnCycles)", for: .normal)
    button.addTarget(self, action: #selector(tapChurn), for: .touchUpInside)
    let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressChurn))
    button.addGestureRecognizer(longPress)
    return UIBarButtonItem(customView: button)
  }()

  private lazy var reuseButton = UIBarButtonItem(
    title: "Reuse: OFF", style: .plain, target: self, action: #selector(tapToggleReuse))

  // MARK: - Lifecycle

  override func viewDidLoad() {
    super.viewDidLoad()
    view.addSubview(mapView)
    view.addSubview(counterLabel)
    NSLayoutConstraint.activate([
      mapView.topAnchor.constraint(equalTo: view.topAnchor),
      mapView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      mapView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      mapView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      counterLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      counterLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      counterLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
    ])

    mapView.delegate = self
    lastZoomBucket = Int(baseZoom)

    navigationController?.navigationBar.isTranslucent = false
    navigationItem.rightBarButtonItems = [churnButton, reuseButton]

    addMarkers()
    updateCounterLabel()
  }

  // MARK: - Markers

  /// Lays the stops out on a grid across a city-scale area, each with a wide label marker and a
  /// numbered pin marker.
  private func addMarkers() {
    let columns = 10
    let rows = Int(ceil(Double(stopCount) / Double(columns)))
    // ~0.11 degrees ≈ 12 km per side around the city centre.
    let latSpan = 0.11
    let lngSpan = 0.11
    let originLat = CLLocationDegrees.newYorkLatitude + latSpan / 2
    let originLng = CLLocationDegrees.newYorkLongitude - lngSpan / 2

    for index in 0..<stopCount {
      let row = index / columns
      let column = index % columns
      let latitude = originLat - (Double(row) / Double(max(rows - 1, 1))) * latSpan
      let longitude = originLng + (Double(column) / Double(columns - 1)) * lngSpan

      let pin = GMSMarker(position: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
      pin.title = "Stop #\(index + 1)"
      pin.icon = icon(kind: .pin, index: index)
      pin.map = mapView

      // Float the label just north of its pin so both are visible.
      let label = GMSMarker(
        position: CLLocationCoordinate2D(latitude: latitude + 0.0008, longitude: longitude))
      label.icon = icon(kind: .label, index: index)
      label.groundAnchor = CGPoint(x: 0.5, y: 1)
      label.zIndex = 1
      label.map = mapView

      stops.append((pin: pin, label: label))
    }
  }

  /// Re-assigns every marker its current-appearance icon. In the default (reuse off) mode this
  /// rasterizes a fresh `UIImage` per marker on every call, uploading new textures each time.
  private func reassignAllIcons() {
    for (index, stop) in stops.enumerated() {
      stop.pin.icon = icon(kind: .pin, index: index)
      stop.label.icon = icon(kind: .label, index: index)
    }
    updateCounterLabel()
  }

  private enum IconKind { case pin, label }

  /// Returns the icon for a stop's current appearance.
  ///
  /// The appearance is a function of the stop index, the churn generation, and the settled zoom
  /// level, folded into the bounded `palette`. With reuse off, every call rasterizes a brand-new
  /// `UIImage` instance (even when pixel-identical to a previous one) — which is what provokes a
  /// fresh texture upload. With reuse on, the first instance for a given appearance is cached and
  /// returned on every subsequent call.
  private func icon(kind: IconKind, index: Int) -> UIImage {
    let paletteIndex = (churnGeneration + lastZoomBucket + index) % palette.count
    let key = "\(kind)-\(index)-\(paletteIndex)"

    if reuseInstances, let cached = iconCache[key] {
      return cached
    }

    let image: UIImage
    switch kind {
    case .pin:
      image = renderPin(number: index + 1, color: palette[paletteIndex])
    case .label:
      image = renderLabel(index: index, color: palette[paletteIndex])
    }

    imageCreationCount += 1
    rasterizedPixels += Double(image.size.width * image.scale) * Double(image.size.height * image.scale)
    if reuseInstances {
      iconCache[key] = image
    }
    return image
  }

  /// Rasterizes a wide, two-line address-style label — the main texture payload.
  ///
  /// Rendered at the display's native, uncapped scale (`.preferred()` resolves to @3x on modern
  /// iPhones). At 300×90 pt this is roughly 240 kilopixels per image at @3x — an order of
  /// magnitude more pool consumption per upload than the small pin, matching the production load
  /// that exhausted the pool. Every invocation returns a distinct `UIImage` instance.
  private func renderLabel(index: Int, color: UIColor) -> UIImage {
    let size = CGSize(width: 300, height: 90)
    let renderer = UIGraphicsImageRenderer(size: size, format: .preferred())
    return renderer.image { _ in
      let rect = CGRect(origin: .zero, size: size).insetBy(dx: 3, dy: 3)
      let bubble = UIBezierPath(roundedRect: rect, cornerRadius: 12)
      UIColor.white.setFill()
      bubble.fill()
      color.setStroke()
      bubble.lineWidth = 3
      bubble.stroke()

      // Colour chip down the leading edge.
      let chip = UIBezierPath(
        roundedRect: CGRect(x: rect.minX + 12, y: rect.minY + 12, width: 10, height: rect.height - 24),
        cornerRadius: 5)
      color.setFill()
      chip.fill()

      // Two lines of generic placeholder text derived from the index.
      let titleLine = "\(120 + index) Example Street" as NSString
      let detailLine =
        "ETA \(String(format: "%02d", 8 + index % 12)):\(String(format: "%02d", (index * 7) % 60)) · \(1 + index % 9) items"
        as NSString
      let titleAttributes: [NSAttributedString.Key: Any] = [
        .font: UIFont.boldSystemFont(ofSize: 20),
        .foregroundColor: UIColor.black,
      ]
      let detailAttributes: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: 16),
        .foregroundColor: UIColor.darkGray,
      ]
      titleLine.draw(at: CGPoint(x: rect.minX + 34, y: rect.minY + 16), withAttributes: titleAttributes)
      detailLine.draw(at: CGPoint(x: rect.minX + 34, y: rect.minY + 48), withAttributes: detailAttributes)
    }
  }

  /// Rasterizes a small numbered pin — a secondary marker alongside each label. Every invocation
  /// returns a distinct `UIImage` instance.
  private func renderPin(number: Int, color: UIColor) -> UIImage {
    let size = CGSize(width: 40, height: 52)
    let renderer = UIGraphicsImageRenderer(size: size, format: .preferred())
    return renderer.image { _ in
      let bodyRect = CGRect(x: 2, y: 2, width: size.width - 4, height: size.width - 4)

      // Pin body.
      color.setFill()
      let body = UIBezierPath(ovalIn: bodyRect)
      // Pointer tail down to the anchor point.
      let tail = UIBezierPath()
      tail.move(to: CGPoint(x: size.width / 2 - 6, y: bodyRect.maxY - 4))
      tail.addLine(to: CGPoint(x: size.width / 2, y: size.height - 2))
      tail.addLine(to: CGPoint(x: size.width / 2 + 6, y: bodyRect.maxY - 4))
      tail.close()
      tail.append(body)
      tail.fill()

      // White ring.
      UIColor.white.setStroke()
      body.lineWidth = 2
      body.stroke()

      // Number.
      let text = "\(number)" as NSString
      let attributes: [NSAttributedString.Key: Any] = [
        .font: UIFont.boldSystemFont(ofSize: 15),
        .foregroundColor: UIColor.white,
      ]
      let textSize = text.size(withAttributes: attributes)
      let textOrigin = CGPoint(
        x: bodyRect.midX - textSize.width / 2, y: bodyRect.midY - textSize.height / 2)
      text.draw(at: textOrigin, withAttributes: attributes)
    }
  }

  // MARK: - Actions

  /// Default churn: re-rasterization passes interleaved with zoom-out/zoom-in animations.
  @objc private func tapChurn() {
    startChurn(withZoom: true)
  }

  /// A/B path: the same passes without camera motion, so a triager can compare churn alone
  /// against churn while zoom-cycling.
  @objc private func longPressChurn(_ recognizer: UILongPressGestureRecognizer) {
    guard recognizer.state == .began else { return }
    startChurn(withZoom: false)
  }

  private func startChurn(withZoom: Bool) {
    churnTimer?.invalidate()
    isChurning = true
    var remaining = churnCycles
    var zoomedOut = false
    churnTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      self.churnGeneration += 1
      self.reassignAllIcons()
      if withZoom {
        zoomedOut.toggle()
        self.mapView.animate(toZoom: zoomedOut ? self.baseZoom - self.zoomSwing : self.baseZoom)
      }
      remaining -= 1
      if remaining <= 0 {
        timer.invalidate()
        self.churnTimer = nil
        self.isChurning = false
        if withZoom {
          self.mapView.animate(toZoom: self.baseZoom)
        }
      }
    }
  }

  @objc private func tapToggleReuse() {
    reuseInstances.toggle()
    iconCache.removeAll()
    reuseButton.title = reuseInstances ? "Reuse: ON" : "Reuse: OFF"
    // Re-apply immediately so the mode change is visible; under reuse this now primes the cache.
    reassignAllIcons()
  }

  private func updateCounterLabel() {
    let megapixels = rasterizedPixels / 1_000_000
    let mode = reuseInstances ? "Reuse ON (workaround)" : "Reuse OFF (repro)"
    counterLabel.text = String(
      format: " %d stops · %d UIImage instances · %.1f MP rasterized · Nav SDK\n%@ ",
      stops.count, imageCreationCount, megapixels, mode)
  }
}

// MARK: - GMSMapViewDelegate

extension MarkerTextureChurnViewController: GMSMapViewDelegate {
  /// Natural churn path: whenever the camera settles at a new integer zoom level, re-rasterize
  /// every icon. Zoom-cycling in and out therefore uploads a fresh set of textures on each
  /// crossing, exactly as an app with zoom-dependent icons does. Skipped while a programmatic
  /// churn is running, which already drives its own re-rasterization.
  func mapView(_ mapView: GMSMapView, idleAt position: GMSCameraPosition) {
    let zoomBucket = Int(position.zoom)
    guard zoomBucket != lastZoomBucket else { return }
    lastZoomBucket = zoomBucket
    guard !isChurning else { return }
    reassignAllIcons()
  }
}

extension CLLocationDegrees {
  static let newYorkLatitude: CLLocationDegrees = 40.761388
  static let newYorkLongitude: CLLocationDegrees = -73.978133
}

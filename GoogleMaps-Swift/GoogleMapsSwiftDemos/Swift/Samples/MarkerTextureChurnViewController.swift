// Copyright 2026 Google LLC. All rights reserved.
//
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this
// file except in compliance with the License. You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software distributed under
// the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF
// ANY KIND, either express or implied. See the License for the specific language governing
// permissions and limitations under the License.
//
//  Created by Adam Rush on 20/07/2026.

import GoogleMaps
import UIKit

/// Reproduces a marker texture pool defect in the Maps SDK for iOS.
///
/// Assigning a `GMSMarker.icon` a fresh `UIImage` instance appears to upload a new marker
/// texture into a bounded, shared pool, keyed on the image's instance identity (the same
/// instance is never re-uploaded; a pixel-identical but freshly created instance is). Apps
/// whose marker icons depend on zoom level or model state naturally produce many distinct
/// `UIImage` instances over time. Once enough textures have been uploaded, markers begin
/// rendering partially cut off, then disappear entirely, and never recover for the lifetime
/// of the map view. No error is surfaced through any API, delegate, or console log.
///
/// This controller drives that churn two ways:
/// - **Naturally**, by re-rasterizing every marker's icon as a fresh instance whenever the
///   camera settles at a new integer zoom level — mirroring an app with zoom-dependent icons.
/// - **Deterministically**, via the "Churn ×50" button, so a triager reproduces without
///   patiently pinch-zooming.
///
/// The "Reuse: OFF/ON" button toggles the client-side workaround: when reuse is on, one
/// long-lived `UIImage` instance is cached per distinct appearance and handed back on every
/// assignment, so no new textures are uploaded and the corruption never appears. The counter
/// label reports the cumulative number of `UIImage` instances rasterized, so a screen
/// recording can correlate upload volume with the moment the markers corrupt.
///
/// Note: the corruption is a GPU-side (Metal) rendering failure and reproduces on physical
/// devices; the iOS Simulator's renderer is not evidence either way.
class MarkerTextureChurnViewController: UIViewController {

  // MARK: - Configuration

  /// Number of markers spread across the visible area. Production saw corruption at ~50.
  private let markerCount = 50

  /// Number of full re-rasterization passes the "Churn ×50" button performs.
  private let churnCycles = 50

  /// A bounded palette of appearances. Each churn pass and each zoom level rotates a
  /// marker through this palette, so the set of *distinct* appearances stays finite — which
  /// is exactly why the identity-caching workaround (Reuse: ON) is able to bound uploads.
  private let palette: [UIColor] = [
    .systemRed, .systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemTeal,
  ]

  // MARK: - State

  /// Cumulative count of `UIImage` instances rasterized this session — i.e. texture uploads
  /// provoked. Shown in the counter label.
  private var imageCreationCount = 0

  /// When true, a single `UIImage` instance is cached per appearance and reused, so repeat
  /// assignments upload no new textures. This is the client-side workaround.
  private var reuseInstances = false

  /// Identity cache used only when `reuseInstances` is true: appearance key -> one instance.
  private var iconCache: [String: UIImage] = [:]

  /// Advanced by each churn pass; rotates every marker's appearance through `palette`.
  private var churnGeneration = 0

  /// The most recent settled integer zoom level, used to detect zoom crossings.
  private var lastZoomBucket = 0

  private var markers: [GMSMarker] = []
  private var churnTimer: Timer?

  // MARK: - Views

  private lazy var mapView: GMSMapView = {
    let camera = GMSCameraPosition(latitude: .newYorkLatitude, longitude: .newYorkLongitude, zoom: 12)
    return GMSMapView(frame: .zero, camera: camera)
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

  private lazy var churnButton = UIBarButtonItem(
    title: "Churn ×\(churnCycles)", style: .plain, target: self, action: #selector(tapChurn))

  private lazy var reuseButton = UIBarButtonItem(
    title: "Reuse: OFF", style: .plain, target: self, action: #selector(tapToggleReuse))

  // MARK: - Lifecycle

  override func viewDidLoad() {
    super.viewDidLoad()
    view.addSubview(mapView)
    mapView.translatesAutoresizingMaskIntoConstraints = false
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
    lastZoomBucket = Int(mapView.camera.zoom)

    navigationController?.navigationBar.isTranslucent = false
    navigationItem.rightBarButtonItems = [churnButton, reuseButton]

    addMarkers()
    updateCounterLabel()
  }

  // MARK: - Markers

  /// Lays the markers out on a grid across a city-scale area and gives each a distinct icon.
  private func addMarkers() {
    let columns = 10
    let rows = Int(ceil(Double(markerCount) / Double(columns)))
    // ~0.11 degrees ≈ 12 km per side around the city centre.
    let latSpan = 0.11
    let lngSpan = 0.11
    let originLat = CLLocationDegrees.newYorkLatitude + latSpan / 2
    let originLng = CLLocationDegrees.newYorkLongitude - lngSpan / 2

    for index in 0..<markerCount {
      let row = index / columns
      let column = index % columns
      let latitude = originLat - (Double(row) / Double(max(rows - 1, 1))) * latSpan
      let longitude = originLng + (Double(column) / Double(columns - 1)) * lngSpan
      let marker = GMSMarker(position: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
      marker.title = "Stop #\(index + 1)"
      marker.icon = icon(forMarkerAt: index)
      marker.map = mapView
      markers.append(marker)
    }
  }

  /// Re-assigns every marker its current-appearance icon. In the default (reuse off) mode this
  /// rasterizes a fresh `UIImage` per marker on every call, uploading new textures each time.
  private func reassignAllIcons() {
    for (index, marker) in markers.enumerated() {
      marker.icon = icon(forMarkerAt: index)
    }
    updateCounterLabel()
  }

  /// Returns the icon for a marker's current appearance.
  ///
  /// The appearance is a function of the marker index, the churn generation, and the settled
  /// zoom level, folded into the bounded `palette`. With reuse off, every call rasterizes a
  /// brand-new `UIImage` instance (even when pixel-identical to a previous one) — which is what
  /// provokes a fresh texture upload. With reuse on, the first instance for a given appearance
  /// is cached and returned on every subsequent call.
  private func icon(forMarkerAt index: Int) -> UIImage {
    let paletteIndex = (churnGeneration + lastZoomBucket + index) % palette.count
    let key = "\(index)-\(paletteIndex)"

    if reuseInstances, let cached = iconCache[key] {
      return cached
    }

    let image = renderPin(number: index + 1, color: palette[paletteIndex])
    imageCreationCount += 1
    if reuseInstances {
      iconCache[key] = image
    }
    return image
  }

  /// Rasterizes a numbered pin. Every invocation returns a distinct `UIImage` instance.
  ///
  /// The larger the raster (in pixels), the faster the texture pool is consumed: production
  /// observed that halving the raster scale roughly halved consumption, so this renders at the
  /// screen's native scale.
  private func renderPin(number: Int, color: UIColor) -> UIImage {
    let size = CGSize(width: 40, height: 52)
    let format = UIGraphicsImageRendererFormat.preferred()
    let renderer = UIGraphicsImageRenderer(size: size, format: format)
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

  @objc private func tapChurn() {
    churnTimer?.invalidate()
    var remaining = churnCycles
    churnTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      self.churnGeneration += 1
      self.reassignAllIcons()
      remaining -= 1
      if remaining <= 0 {
        timer.invalidate()
        self.churnTimer = nil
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
    let mode = reuseInstances ? "Reuse ON (workaround)" : "Reuse OFF (repro)"
    counterLabel.text = " UIImage instances created: \(imageCreationCount)\n\(mode) "
  }
}

// MARK: - GMSMapViewDelegate

extension MarkerTextureChurnViewController: GMSMapViewDelegate {
  /// Natural churn path: whenever the camera settles at a new integer zoom level, re-rasterize
  /// every marker's icon. Zoom-cycling in and out therefore uploads a fresh set of textures on
  /// each crossing, exactly as an app with zoom-dependent icons does.
  func mapView(_ mapView: GMSMapView, idleAt position: GMSCameraPosition) {
    let zoomBucket = Int(position.zoom)
    guard zoomBucket != lastZoomBucket else { return }
    lastZoomBucket = zoomBucket
    reassignAllIcons()
  }
}

extension CLLocationDegrees {
  static let newYorkLatitude: CLLocationDegrees = 40.761388
  static let newYorkLongitude: CLLocationDegrees = -73.978133
}

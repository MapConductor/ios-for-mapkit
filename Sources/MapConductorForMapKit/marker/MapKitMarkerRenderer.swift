import CoreGraphics
import CoreLocation
import MapKit
@_spi(MapConductorDriver) import MapConductorCore

@MainActor
final class MapKitMarkerRenderer: MarkerOverlayRendererProtocol, MarkerDrawOrderFrameReceiver {
    typealias ActualMarker = MKPointAnnotation

    private static let maxConcurrentAnimations = 30
    private static let minAnimationUpdateInterval: CFTimeInterval = 1.0 / 4.0

    weak var mapView: MKMapView?
    /// 重なり順を出すときの地図の向き（``MarkerDrawOrder``）。回すとコントローラが差し替える。
    private var drawOrderFrame: MarkerDrawOrder.Frame = .northUp
    private let markerManager: MarkerManager<MKPointAnnotation>
    /// The overlay runs of each marker's animations: the latest one shows the marker.
    private let animationRuns = MarkerAnimationRuns()
    private var markerAnnotationViews: [String: MKAnnotationView] = [:]
    private var markerAnimationRunners: [String: MarkerAnimationRunner] = [:]
    private var deferredAnimateAttemptsById: [String: Int] = [:]
    private var lastAnimationUpdateTimeById: [String: CFTimeInterval] = [:]
    private var lastChangeBatchTime: CFTimeInterval = 0
    private var pendingChangeParams: [MarkerOverlayChangeParams<MKPointAnnotation>] = []
    private var pendingChangeTask: Task<Void, Never>?

    /// When set, drop/bounce animations run on the screen-space overlay layer
    /// (projection-independent: correct on tilted/rotated views) and the
    /// native marker stays hidden for the duration.
    var animationOverlay: (any MarkerAnimationOverlayHost)?

    var animateStartListener: OnMarkerEventHandler?
    var animateEndListener: OnMarkerEventHandler?

    init(mapView: MKMapView?, markerManager: MarkerManager<MKPointAnnotation>) {
        self.mapView = mapView
        self.markerManager = markerManager
    }

    deinit {
        MCLog.marker("MapKitMarkerRenderer.deinit")
        pendingChangeTask?.cancel()
        pendingChangeTask = nil
        pendingChangeParams.removeAll()
        markerAnimationRunners.values.forEach { $0.stop() }
        markerAnimationRunners.removeAll()
    }

    func onAdd(data: [MarkerOverlayAddParams]) async -> [MKPointAnnotation?] {
        guard let mapView else { return [] }
        MCLog.marker("MapKitMarkerRenderer.onAdd count=\(data.count)")
        return data.map { params in
            let annotation = MapConductorPointAnnotation(
                markerState: params.state,
                bitmapIcon: params.bitmapIcon
            )
            mapView.addAnnotation(annotation)
            return annotation
        }
    }

    func onChange(data: [MarkerOverlayChangeParams<MKPointAnnotation>]) async -> [MKPointAnnotation?] {
        if !data.isEmpty { MCLog.marker("MapKitMarkerRenderer.onChange count=\(data.count)") }
        let now = CACurrentMediaTime()
        if now - lastChangeBatchTime < Self.minAnimationUpdateInterval {
            mergePendingChanges(data)
            schedulePendingChanges(after: Self.minAnimationUpdateInterval - (now - lastChangeBatchTime))
            return data.map { $0.prev.marker }
        }
        lastChangeBatchTime = now
        return applyChangeParams(data)
    }

    func onRemove(data: [MarkerEntity<MKPointAnnotation>]) async {
        guard let mapView else { return }
        for entity in data {
            markerAnimationRunners[entity.state.id]?.stop()
            markerAnimationRunners.removeValue(forKey: entity.state.id)
            if let annotation = entity.marker {
                mapView.removeAnnotation(annotation)
            }
            markerAnnotationViews.removeValue(forKey: entity.state.id)
        }
    }

    func onAnimate(entity: MarkerEntity<MKPointAnnotation>) async {
        guard markerAnimationRunners[entity.state.id] == nil else { return }
        guard let animation = entity.state.getAnimation() else { return }

        switch animation {
        case .Drop:
            await animateMarkerDrop(entity: entity, duration: Settings.Default.markerDropAnimateInterval)
        case .Bounce:
            await animateMarkerBounce(entity: entity, duration: Settings.Default.markerBounceAnimateInterval)
        }
    }

    private func animateMarkerDrop(entity: MarkerEntity<MKPointAnnotation>, duration: CFTimeInterval) async {
        await animateMarker(entity: entity, animation: .Drop, duration: duration)
    }

    private func animateMarkerBounce(entity: MarkerEntity<MKPointAnnotation>, duration: CFTimeInterval) async {
        await animateMarker(entity: entity, animation: .Bounce, duration: duration)
    }

    private func animateMarker(
        entity: MarkerEntity<MKPointAnnotation>,
        animation: MarkerAnimation,
        duration: CFTimeInterval
    ) async {
        guard let mapView, let annotation = entity.marker else { return }

        // Preferred path: animate the marker image on the screen-space overlay.
        // Projection-independent, so rotated/tilted cameras stay correct. The
        // annotation view stays hidden (alpha 0, set for pending animations)
        // and is revealed at the target when the overlay finishes.
        if let overlay = animationOverlay {
            let target = CLLocationCoordinate2D(
                latitude: entity.state.position.latitude,
                longitude: entity.state.position.longitude
            )
            annotation.coordinate = target
            animateStartListener?(entity.state)
            let icon = (entity.state.icon ?? DefaultMarkerIcon()).toBitmapIcon()
            let id = entity.state.id
            animationRuns.play(
                on: overlay,
                state: entity.state,
                icon: icon,
                animation: animation,
                duration: duration,
                hide: { mapView.view(for: annotation)?.alpha = 0 },
                show: { [weak self] in
                    // The annotation registered now: the controller may have replaced it.
                    guard let self, let current = self.markerManager.getEntity(id),
                          let annotation = current.marker else { return }
                    annotation.coordinate = CLLocationCoordinate2D(
                        latitude: current.state.position.latitude,
                        longitude: current.state.position.longitude
                    )
                    self.mapView?.view(for: annotation)?.alpha = 1
                },
                ended: { [weak self] in self?.animateEndListener?(entity.state) }
            )
            return
        }

        guard let annotationView = mapView.view(for: annotation) else {
            await deferAnimate(entity: entity)
            return
        }

        if markerAnimationRunners.count >= Self.maxConcurrentAnimations {
            applyImmediatePosition(for: entity, to: annotation)
            return
        }

        let target = CLLocationCoordinate2D(
            latitude: entity.state.position.latitude,
            longitude: entity.state.position.longitude
        )

        // Check if marker target is visible on screen
        let targetPoint = mapView.convert(target, toPointTo: mapView)
        if !mapView.bounds.contains(targetPoint) {
            applyImmediatePosition(for: entity, to: annotation)
            return
        }

        MCLog.marker("MapKitMarkerRenderer.onAnimate start id=\(entity.state.id) anim=\(animation) bounds=\(String(describing: mapView.bounds))")
        mapView.layoutIfNeeded()
        if mapView.window == nil || mapView.bounds.isEmpty {
            MCLog.marker("MapKitMarkerRenderer.onAnimate defer id=\(entity.state.id) reason=windowOrBounds")
            await deferAnimate(entity: entity)
            return
        }

        let startPoint = CGPoint(x: targetPoint.x, y: Self.animationStartY(in: mapView.bounds))
        let startCoord = mapView.convert(startPoint, toCoordinateFrom: mapView)
        let startBackPoint = mapView.convert(startCoord, toPointTo: mapView)

        MCLog.marker(
            "MapKitMarkerRenderer.onAnimate id=\(entity.state.id) targetPoint=\(String(describing: targetPoint)) startPoint=\(String(describing: startPoint)) startBackPoint=\(String(describing: startBackPoint))"
        )

        if !targetPoint.x.isFinite || !targetPoint.y.isFinite || !startBackPoint.x.isFinite || !startBackPoint.y.isFinite {
            MCLog.marker("MapKitMarkerRenderer.onAnimate defer id=\(entity.state.id) reason=nonFiniteProjection")
            await deferAnimate(entity: entity)
            return
        }

        let deltaX = abs(startBackPoint.x - targetPoint.x)
        let deltaY = abs(startBackPoint.y - startPoint.y)
        if deltaX > 4.0 || deltaY > 4.0 {
            MCLog.marker("MapKitMarkerRenderer.onAnimate defer id=\(entity.state.id) reason=projectionMismatch dx=\(deltaX) dy=\(deltaY)")
            await deferAnimate(entity: entity)
            return
        }

        if targetPoint.y > 1,
           abs(startCoord.latitude - target.latitude) < 1e-10,
           abs(startCoord.longitude - target.longitude) < 1e-10 {
            MCLog.marker("MapKitMarkerRenderer.onAnimate defer id=\(entity.state.id) reason=projectionNotReady")
            await deferAnimate(entity: entity)
            return
        }

        // Set initial position offscreen
        annotationView.alpha = 1
        annotation.coordinate = startCoord

        animateStartListener?(entity.state)

        let startGeoPoint = GeoPoint(latitude: startCoord.latitude, longitude: startCoord.longitude, altitude: 0)
        let targetGeoPoint = GeoPoint(latitude: target.latitude, longitude: target.longitude, altitude: 0)
        let pathPoints = animation == .Bounce
            ? bouncePath(for: mapView, target: target)
            : MarkerAnimationRunner.makeLinearPath(start: startGeoPoint, target: targetGeoPoint)

        let runner = MarkerAnimationRunner(
            duration: duration,
            pathPoints: pathPoints,
            onUpdate: { [weak self] point in
                guard let self else { return }
                let now = CACurrentMediaTime()
                let lastUpdate = self.lastAnimationUpdateTimeById[entity.state.id] ?? 0
                if now - lastUpdate < Self.minAnimationUpdateInterval {
                    return
                }
                self.lastAnimationUpdateTimeById[entity.state.id] = now
                annotation.coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
            },
            onCompletion: { [weak self] in
                annotation.coordinate = target
                entity.state.animate(nil)
                self?.markerAnimationRunners[entity.state.id] = nil
                self?.lastAnimationUpdateTimeById.removeValue(forKey: entity.state.id)
                MCLog.marker("MapKitMarkerRenderer.onAnimate end id=\(entity.state.id)")
                self?.animateEndListener?(entity.state)
            }
        )
        markerAnimationRunners[entity.state.id] = runner
        runner.start()
    }

    private func deferAnimate(entity: MarkerEntity<MKPointAnnotation>) async {
        let id = entity.state.id
        let attempts = (deferredAnimateAttemptsById[id] ?? 0) + 1
        deferredAnimateAttemptsById[id] = attempts
        MCLog.marker("MapKitMarkerRenderer.deferAnimate id=\(id) attempt=\(attempts)")
        guard attempts <= 20 else {
            deferredAnimateAttemptsById.removeValue(forKey: id)
            MCLog.marker("MapKitMarkerRenderer.deferAnimate id=\(id) givingUp")
            if let annotation = entity.marker {
                applyImmediatePosition(for: entity, to: annotation)
            } else {
                entity.state.animate(nil)
                animateEndListener?(entity.state)
            }
            return
        }
        try? await Task.sleep(nanoseconds: 16_000_000) // ~1 frame
        await onAnimate(entity: entity)
    }

    private func applyImmediatePosition(
        for entity: MarkerEntity<MKPointAnnotation>,
        to annotation: MKPointAnnotation
    ) {
        entity.state.animate(nil)
        if let annotationView = mapView?.view(for: annotation) {
            annotationView.alpha = 1
        }
        annotation.coordinate = CLLocationCoordinate2D(
            latitude: entity.state.position.latitude,
            longitude: entity.state.position.longitude
        )
        animateEndListener?(entity.state)
    }

    func onPostProcess() async {
        // No-op: MapKit applies changes directly on each annotation.
        _ = markerManager
    }

    func unbind() {
        markerAnimationRunners.values.forEach { $0.stop() }
        markerAnimationRunners.removeAll()
        pendingChangeTask?.cancel()
        pendingChangeTask = nil
        pendingChangeParams.removeAll()
        markerAnnotationViews.removeAll()
        mapView = nil
    }

    /// ``MarkerDrawOrder`` を MapKit の `zPriority`（Float、0...1000、既定 500、大きいほど手前）へ写す。
    ///
    /// `500 + 5 × key`。zIndex は ±``zPriorityZIndexSpan`` に丸める（それを超える zIndex どうしは
    /// 区別しない）。1 段を 5 にするのは、同じ zIndex の中の画面上の順位（key の小数部）を
    /// Float でも数百 m 程度まで区別できるようにするため。選択中のビューは MapKit が
    /// `selectedZPriority`（1000）へ上げる。
    static func zPriority(
        for state: MarkerState,
        frame: MarkerDrawOrder.Frame = .northUp
    ) -> MKAnnotationViewZPriority {
        let zIndex = state.zIndex.map { min(max($0, -zPriorityZIndexSpan), zPriorityZIndexSpan) }
        let key = MarkerDrawOrder.key(zIndex: zIndex, position: state.position, frame: frame)
        return MKAnnotationViewZPriority(rawValue: Float(500.0 + 5.0 * key))
    }

    /// 回したら、同じ zIndex の中の順位（画面で下ほど手前）を付け直す。画面外でビューの無い
    /// マーカーは、ビューが付くときに ``configureAnnotationView(_:for:bitmapIcon:)`` が新しい向きで書く。
    func onDrawOrderFrameChanged(_ frame: MarkerDrawOrder.Frame, entities: [MarkerEntity<MKPointAnnotation>]) async {
        drawOrderFrame = frame
        guard let mapView else { return }
        for entity in entities {
            guard let annotation = entity.marker, let view = mapView.view(for: annotation) else { continue }
            let priority = Self.zPriority(for: entity.state, frame: frame)
            if view.zPriority != priority { view.zPriority = priority }
        }
    }

    /// ``zPriority(for:)`` が区別する zIndex の絶対値の上限。
    static let zPriorityZIndexSpan = 99

    func configureAnnotationView(_ view: MKAnnotationView, for state: MarkerState, bitmapIcon: BitmapIcon) {
        view.image = bitmapIcon.bitmap
        view.isDraggable = state.draggable
        view.canShowCallout = false

        // Enable user interaction for dragging
        view.isEnabled = true

        // Store for later reference
        markerAnnotationViews[state.id] = view

        // 重なり順。ビューは使い回されるので、毎回書く（書かないと前のマーカーの値が残る）。
        view.zPriority = Self.zPriority(for: state, frame: drawOrderFrame)

        // Set anchor point based on icon anchor
        // MapKit's centerOffset is from the annotation coordinate to the view center
        // So y-axis needs to be inverted
        view.centerOffset = CGPoint(
            x: (bitmapIcon.anchor.x - 0.5) * bitmapIcon.bitmap.size.width,
            y: -(bitmapIcon.anchor.y - 0.5) * bitmapIcon.bitmap.size.height
        )

        // Hide initially if animation is specified
        if state.getAnimation() != nil && markerAnimationRunners[state.id] == nil {
            view.alpha = 0
        } else {
            view.alpha = 1
        }
    }

    private func applyChangeParams(
        _ data: [MarkerOverlayChangeParams<MKPointAnnotation>]
    ) -> [MKPointAnnotation?] {
        data.map { params in
            guard let annotation = params.prev.marker else { return nil }
            annotation.coordinate = CLLocationCoordinate2D(
                latitude: params.current.state.position.latitude,
                longitude: params.current.state.position.longitude
            )

            if let annotationView = mapView?.view(for: annotation) {
                configureAnnotationView(annotationView, for: params.current.state, bitmapIcon: params.bitmapIcon)
            }

            return annotation
        }
    }

    private func mergePendingChanges(_ data: [MarkerOverlayChangeParams<MKPointAnnotation>]) {
        // Multiple markers can each request a change within the same throttle window
        // (e.g. several markers moving on one camera update). Merge by marker id instead
        // of overwriting the whole batch, otherwise only the last-processed marker's
        // change would survive and the others would appear "stuck".
        for params in data {
            if let index = pendingChangeParams.firstIndex(where: { $0.current.state.id == params.current.state.id }) {
                pendingChangeParams[index] = params
            } else {
                pendingChangeParams.append(params)
            }
        }
    }

    private func schedulePendingChanges(after delay: CFTimeInterval) {
        if pendingChangeTask != nil { return }
        pendingChangeTask = Task { [weak self] in
            let delayNanos = UInt64(max(0, delay) * 1_000_000_000)
            if delayNanos > 0 {
                try? await Task.sleep(nanoseconds: delayNanos)
            }
            await self?.flushPendingChanges()
        }
    }

    @MainActor
    private func flushPendingChanges() async {
        pendingChangeTask = nil
        guard !pendingChangeParams.isEmpty else { return }
        lastChangeBatchTime = CACurrentMediaTime()
        _ = applyChangeParams(pendingChangeParams)
        pendingChangeParams.removeAll()
    }

    private func bouncePath(for mapView: MKMapView, target: CLLocationCoordinate2D) -> [GeoPoint] {
        let targetPoint = mapView.convert(target, toPointTo: mapView)
        let startY = Self.animationStartY(in: mapView.bounds)
        let startPoint = CGPoint(x: targetPoint.x, y: startY)
        let distance = targetPoint.y - startY
        var point = targetPoint
        var path: [GeoPoint] = []

        // Start from above the top edge (offscreen), same as Drop.
        path.append(geoPoint(for: startPoint, mapView: mapView))

        var coefficient: CGFloat = 0.5
        point.y = startY + distance * coefficient

        while coefficient > 0 {
            path.append(geoPoint(for: point, mapView: mapView))

            point.y = startY + distance
            path.append(geoPoint(for: point, mapView: mapView))

            coefficient -= 0.15
            point.y = startY + (distance - distance * max(coefficient, 0))
        }
        path.append(GeoPoint(latitude: target.latitude, longitude: target.longitude, altitude: 0))
        return path
    }

    private func geoPoint(for point: CGPoint, mapView: MKMapView) -> GeoPoint {
        let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
        return GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
    }

    private static func animationStartY(in bounds: CGRect) -> CGFloat {
        -max(32.0, bounds.height * 0.2)
    }
}

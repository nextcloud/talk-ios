//
// SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

// Based on https://developer.apple.com/documentation/vision/applying_matte_effects_to_people_in_images_and_video

import Foundation
import Vision
import CoreImage.CIFilterBuiltins
import MetalKit

@objc protocol NCCameraControllerDelegate {
    @objc func didDrawFirstFrameOnLocalView()
    @objc func cameraSessionWasInterrupted()
    @objc func cameraSessionInterruptionEnded()
}

@objcMembers
class NCCameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, MTKViewDelegate {

    public weak var delegate: NCCameraControllerDelegate?

    // State
    private var backgroundBlurEnabled = NCUserDefaults.backgroundBlurEnabled()
    private var usingFrontCamera = true
    private var previousOrientationBeforeUpsideDown: UIDeviceOrientation?
    private var deviceOrientation: UIDeviceOrientation = UIDevice.current.orientation
    private var videoRotation: RTCVideoRotation = ._0
    private var firstLocalViewFrameDrawn = false

    // AVFoundation
    private var session: AVCaptureSession?
    // Configuration on the concurrent global queue let two switchCamera calls interleave remove and add
    private let sessionQueue = DispatchQueue(label: "talk.camera.session", qos: .userInitiated)
    // AVFoundation requires a serial queue, a concurrent one never counts as busy so late frames are not discarded
    private let videoQueue = DispatchQueue(label: "talk.camera.video", qos: .userInteractive)
    // Only accessed on sessionQueue
    private var captureEnabled: Bool

    // WebRTC
    private var videoSource: RTCVideoSource
    private var videoCapturer: RTCVideoCapturer
    private let framerateLimit = 30.0

    // Vision
    private let requestHandler = VNSequenceRequestHandler()
    private var segmentationRequest: VNGeneratePersonSegmentationRequest!

    // Metal
    private var metalDevice: MTLDevice!
    private var metalCommandQueue: MTLCommandQueue!

    public weak var localView: MTKView? {
        didSet {
            localView?.device = metalDevice
            localView?.isPaused = true
            localView?.enableSetNeedsDisplay = false
            localView?.delegate = self
            localView?.framebufferOnly = false
            localView?.contentMode = .scaleAspectFit
        }
    }

    // Core image
    private var context: CIContext!
    private var lastImage: CIImage?
    private let previewColorSpace = CGColorSpaceCreateDeviceRGB()

    // MARK: - Init

    init(videoSource: RTCVideoSource, videoCapturer: RTCVideoCapturer, captureEnabled: Bool) {
        self.videoSource = videoSource
        self.videoCapturer = videoCapturer
        self.captureEnabled = captureEnabled

        super.init()

        initMetal()
        initVisionRequests()
        initAVCaptureSession()

        NotificationCenter.default.addObserver(self, selector: #selector(deviceOrientationDidChangeNotification), name: UIDevice.orientationDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionWasInterrupted(notification:)), name: AVCaptureSession.wasInterruptedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterruptionEnded(notification:)), name: AVCaptureSession.interruptionEndedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError(notification:)), name: AVCaptureSession.runtimeErrorNotification, object: nil)
        self.updateVideoRotationBasedOnDeviceOrientation()
    }

    deinit {
        session?.stopRunning()
    }

    func initMetal() {
        metalDevice = MTLCreateSystemDefaultDevice()
        metalCommandQueue = metalDevice.makeCommandQueue()

        // Every video frame is new, so caching intermediates only costs memory
        context = CIContext(mtlDevice: metalDevice, options: [.cacheIntermediates: false])
    }

    func initVisionRequests() {
        // Create a request to segment a person from an image.
        segmentationRequest = VNGeneratePersonSegmentationRequest()
        segmentationRequest.qualityLevel = .balanced
        segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func switchCamera() {
        sessionQueue.async { [weak self] in
            guard let self, let session = self.session else { return }

            let oldInput = session.inputs.first
            guard let newInput = self.usingFrontCamera ? self.getBackCameraInput() : self.getFrontCameraInput() else { return }

            if let oldInput {
                session.removeInput(oldInput)
            }

            // Stop and restart the session to prevent a weird glitch when rotating our local view
            session.stopRunning()

            // addInput raises when the session refuses the input, keep the old camera in that case
            if session.canAddInput(newInput) {
                session.addInput(newInput)
                self.usingFrontCamera.toggle()
            } else if let oldInput, session.canAddInput(oldInput) {
                session.addInput(oldInput)
            }

            // We need to set the orientation again, because otherweise after switching the video is turned
            session.outputs.first?.connections.first?.videoOrientation = .portrait

            if self.captureEnabled {
                session.startRunning()
            }

            self.updateVideoRotationBasedOnDeviceOrientation()
        }
    }

    // See ARDCaptureController from the WebRTC project
    func getVideoFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let settings = NCSettingsController.sharedInstance().videoSettingsModel
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)

        let targetWidth = settings.currentVideoResolutionWidthFromStore()
        let targetHeight = settings.currentVideoResolutionHeightFromStore()
        var selectedFormat: AVCaptureDevice.Format?
        var currentDiff = INT_MAX

        for format in formats {
            let dimension = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let diff = abs(targetWidth - dimension.width) + abs(targetHeight - dimension.height)

            if diff < currentDiff {
                selectedFormat = format
                currentDiff = diff
            }
        }

        return selectedFormat
    }

    // See ARDCaptureController from the WebRTC project
    func getVideoFps(for format: AVCaptureDevice.Format) -> Double {
        var maxFramerate = 0.0

        for fpsRange in format.videoSupportedFrameRateRanges {
            maxFramerate = fmax(maxFramerate, fpsRange.maxFrameRate)
        }

        return fmin(maxFramerate, framerateLimit)
    }

    func setFormat(for device: AVCaptureDevice) {
        if let format = getVideoFormat(for: device) {
            do {
                try device.lockForConfiguration()
                device.activeFormat = format

                let fps = Int32(getVideoFps(for: format))
                device.activeVideoMinFrameDuration = CMTimeMake(value: 1, timescale: fps)

                device.unlockForConfiguration()
            } catch {
                print("Could not lock configuration")
            }
        }
    }

    func getFrontCameraInput() -> AVCaptureDeviceInput? {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            print("Error getting AVCaptureDevice.")
            return nil
        }

        self.setFormat(for: device)

        guard let input = try? AVCaptureDeviceInput(device: device) else {
            print("Error getting AVCaptureDeviceInput")
            return nil
        }

        return input
    }

    func getBackCameraInput() -> AVCaptureDeviceInput? {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            print("Error getting AVCaptureDevice.")
            return nil
        }

        self.setFormat(for: device)

        guard let input = try? AVCaptureDeviceInput(device: device) else {
            print("Error getting AVCaptureDeviceInput")
            return nil
        }

        return input
    }

    func initAVCaptureSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session = AVCaptureSession()

            self.session?.sessionPreset = .inputPriority

            // Keep the camera running while the app is in the background during
            // Picture in Picture on devices that support multitasking camera access
            if self.session?.isMultitaskingCameraAccessSupported ?? false {
                self.session?.isMultitaskingCameraAccessEnabled = true
            }

            if let input = self.usingFrontCamera ? self.getFrontCameraInput() : self.getBackCameraInput() {
                self.session?.addInput(input)
            }

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: self.videoQueue)

            self.session?.addOutput(output)
            output.connections.first?.videoOrientation = .portrait

            if self.captureEnabled {
                self.session?.startRunning()
            }
        }
    }

    public func stopAVCaptureSession() {
        self.session?.stopRunning()
    }

    // A disabled video track still gets every camera frame, draws the hidden preview and encodes black frames
    public func setCaptureEnabled(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, self.captureEnabled != enabled else { return }

            self.captureEnabled = enabled

            if enabled {
                self.session?.startRunning()
            } else {
                self.session?.stopRunning()
            }
        }
    }

    public func isMultitaskingCameraAccessEnabled() -> Bool {
        return session?.isMultitaskingCameraAccessEnabled ?? false
    }

    public func isUsingFrontCamera() -> Bool {
        return usingFrontCamera
    }

    // MARK: - Public switches

    public func enableBackgroundBlur(enable: Bool) {
        videoQueue.async {
            self.backgroundBlurEnabled = enable
            NCUserDefaults.setBackgroundBlurEnabled(enable)
        }
    }

    public func isBackgroundBlurEnabled() -> Bool {
        return self.backgroundBlurEnabled
    }

    // MARK: - Videoframe processing

    func blend(original frameImage: CIImage,
               mask maskPixelBuffer: CVPixelBuffer) -> CIImage? {

        // Create CIImage objects for the video frame and the segmentation mask.
        let originalImage = frameImage.oriented(.right)
        var maskImage = CIImage(cvPixelBuffer: maskPixelBuffer)

        // Scale the mask image to fit the bounds of the video frame.
        let scaleX = originalImage.extent.width / maskImage.extent.width
        let scaleY = originalImage.extent.height / maskImage.extent.height
        maskImage = maskImage.transformed(by: .init(scaleX: scaleX, y: scaleY))

        // Blur only the background pixels, so the person's colours don't bleed into it as a glow around the silhouette
        let inverseMask = maskImage.applyingFilter("CIColorInvert")
        let backgroundOnly = originalImage.applyingFilter("CIBlendWithRedMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: inverseMask
        ])

        // Use "clampedToExtent()" to prevent black borders after applying the gaussian blur
        // Make sure to crop the image back afterwards to its original size, otherwise the result is disorted
        // Unpremultiplying normalises the blur by the blurred background weight
        let backgroundImage = backgroundOnly.clampedToExtent()
            .applyingGaussianBlur(sigma: 8)
            .cropped(to: originalImage.extent)
            .unpremultiplyingAlpha()
            .settingAlphaOne(in: originalImage.extent)

        // Blend the original, background, and mask images.
        let blendFilter = CIFilter.blendWithRedMask()
        blendFilter.inputImage = originalImage
        blendFilter.backgroundImage = backgroundImage
        blendFilter.maskImage = maskImage

        // Return the new blended image
        return blendFilter.outputImage?.oriented(.left)
    }

    func processVideoFrame(_ framePixelBuffer: CVPixelBuffer, _ sampleBuffer: CMSampleBuffer) {
        let pixelBuffer = framePixelBuffer
        var frameImage = CIImage(cvPixelBuffer: framePixelBuffer)

        if self.backgroundBlurEnabled {
            // Perform the requests on the pixel buffer that contains the video frame.
            try? requestHandler.perform([segmentationRequest],
                                        on: pixelBuffer,
                                        orientation: .right)

            // Get the pixel buffer that contains the mask image.
            guard let maskPixelBuffer = segmentationRequest.results?.first?.pixelBuffer else {
                return
            }

            // Process the images.
            if let newImage = blend(original: frameImage, mask: maskPixelBuffer) {
                context.render(newImage, to: pixelBuffer)
                // Preview the rendered buffer, reusing newImage would run the whole blur again
                frameImage = CIImage(cvPixelBuffer: pixelBuffer)
            }
        }

        // Sent before drawing the preview, because waiting for a drawable can block this queue
        let timeStampNs =  CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * Float64(NSEC_PER_SEC)
        let rtcpixelBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let videoFrame: RTCVideoFrame? = RTCVideoFrame(buffer: rtcpixelBuffer, rotation: videoRotation, timeStampNs: Int64(timeStampNs))

        if let videoFrame = videoFrame {
            self.videoSource.capturer(self.videoCapturer, didCapture: videoFrame)
        }

        self.lastImage = frameImage

        if let localView {
            localView.draw()

            if !self.firstLocalViewFrameDrawn {
                self.delegate?.didDrawFirstFrameOnLocalView()
                self.firstLocalViewFrameDrawn = true
            }
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = sampleBuffer.imageBuffer else {
            return
        }

        self.processVideoFrame(pixelBuffer, sampleBuffer)
    }

    // MARK: - MTKViewDelegate

    func draw(in view: MTKView) {
        guard let commandBuffer = metalCommandQueue.makeCommandBuffer(),
              let currentDrawable = view.currentDrawable,
              let localView = localView,
              var ciImage = lastImage else {
            return
        }

        // Correctly rotate the local image
        if videoRotation == ._180 {
            ciImage = ciImage.oriented(.down)

            // Rotate the local image on iPhones to match the previous landscape orientation when in UpsideDown.
            // Since the localView frame doesn't change when transitioning from landscape to UpsideDown.
            if UIDevice.current.userInterfaceIdiom == .phone,
               let previousLandscapeOrientation = previousOrientationBeforeUpsideDown {

                if previousLandscapeOrientation == .landscapeLeft {
                    ciImage = usingFrontCamera ? ciImage.oriented(.left) : ciImage.oriented(.right)
                } else if previousLandscapeOrientation == .landscapeRight {
                    ciImage = usingFrontCamera ? ciImage.oriented(.right) : ciImage.oriented(.left)
                }
            }

        } else if videoRotation == ._90 {
            ciImage = ciImage.oriented(.right)
        } else if videoRotation == ._270 {
            ciImage = ciImage.oriented(.left)
        }

        // Mirror local image when using front camera
        if usingFrontCamera {
            let mirrorTransform = CGAffineTransform(translationX: ciImage.extent.width, y: 0).scaledBy(x: -1, y: 1)
            ciImage = ciImage.transformed(by: mirrorTransform)
        }

        // make sure the image is full screen
        let drawSize = localView.drawableSize
        let scaleX = drawSize.width / ciImage.extent.width
        let scaleY = drawSize.height / ciImage.extent.height

        var scale = scaleX

        // Make sure we use the smaller scale
        if scaleY < scaleX {
            scale = scaleY
        }

        // Make sure to scale by keeping the aspect ratio
        let newImage = ciImage.transformed(by: .init(scaleX: scale, y: scale))

        // render into the metal texture
        self.context.render(newImage,
                              to: currentDrawable.texture,
                              commandBuffer: commandBuffer,
                              bounds: newImage.extent,
                              colorSpace: previewColorSpace)

        // register drawwable to command buffer
        commandBuffer.present(currentDrawable)
        commandBuffer.commit()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Delegate method not implemented.
    }

    // MARK: - Notifications

    func sessionWasInterrupted(notification: Notification) {
        guard let session = notification.object as? AVCaptureSession, session === self.session else { return }

        // The system interrupts the capture session when the camera is not available
        // anymore, e.g. when the Picture in Picture window is stashed to the side of
        // the screen while using the camera in the background
        if let reason = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int {
            print("Capture session was interrupted, reason \(reason)")
        }

        delegate?.cameraSessionWasInterrupted()
    }

    func sessionInterruptionEnded(notification: Notification) {
        guard let session = notification.object as? AVCaptureSession, session === self.session else { return }

        print("Capture session interruption ended")

        // The session should resume on its own when the interruption ended,
        // but make sure it is really running again
        self.sessionQueue.async { [weak self] in
            guard let self, self.captureEnabled, let session = self.session, !session.isRunning else { return }

            session.startRunning()
        }

        delegate?.cameraSessionInterruptionEnded()
    }

    func sessionRuntimeError(notification: Notification) {
        guard let session = notification.object as? AVCaptureSession, session === self.session else { return }

        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
        print("Capture session runtime error: \(String(describing: error))")

        // Try to restart the session after a runtime error
        self.sessionQueue.async { [weak self] in
            guard let self, self.captureEnabled else { return }

            self.session?.startRunning()
        }
    }

    func deviceOrientationDidChangeNotification() {
        let currentOrientation = UIDevice.current.orientation

        // The app doesn't support UpsideDown orientation on iPhones, so the local view stays in landscape when
        // transitioning from a landscape orientation to UpsideDown.
        // We need to track the last landscape orientation to rotate the local view correctly.
        if currentOrientation == .portraitUpsideDown, deviceOrientation.isLandscape {
            previousOrientationBeforeUpsideDown = deviceOrientation
        } else if currentOrientation != .portraitUpsideDown {
            previousOrientationBeforeUpsideDown = nil
        }

        deviceOrientation = currentOrientation
        updateVideoRotationBasedOnDeviceOrientation()
    }

    func updateVideoRotationBasedOnDeviceOrientation() {
        // Handle video rotation based on device orientation
        if deviceOrientation == .portrait {
            videoRotation = ._0
        } else if deviceOrientation == .portraitUpsideDown {
            videoRotation = ._180
        } else if deviceOrientation == .landscapeRight {
            videoRotation = usingFrontCamera ? ._270 : ._90
        } else if deviceOrientation == .landscapeLeft {
            videoRotation = usingFrontCamera ? ._90 : ._270
        }
    }
}

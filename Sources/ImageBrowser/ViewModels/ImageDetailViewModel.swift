import Foundation
import SwiftUI
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins

/// 全进程共用的 `CIContext`，用于缩小并生成 2× 目标位图后的最终 `unsharpMask` 锐化。
///
/// 缩放已改由 CoreGraphics 的 `.high` 插值完成；这里只保留最后一步锐化，
/// 避免在 6000 万像素原图上再跑高斯模糊与 Lanczos 卷积。
private let sharedCIContext = CIContext(options: [
    .useSoftwareRenderer: false,  // 使用GPU加速
    .cacheIntermediates: false    // 不缓存中间结果，减少内存占用
])

class ImageDetailViewModel: ObservableObject {
    @Published var imageItem: ImageItem?
    @Published var fullImage: NSImage?

    // 小变大的锐化参数在下面设smallToBigIntensity
    private let sharpenIntensity: Double = 1.4
    private let sharpenRadius: Double = 1

    // 图片缓存系统
    let imageCache = NSCache<NSString, NSImage>()

    // MARK: - 解码队列（P0-3 修复新增）

    /// 主图解码专用队列（并发）。
    /// 把「读盘 + 解码 + CoreGraphics 高质量缩放 + 最终锐化」从主线程挪到这里执行。
    private let decodeQueue = DispatchQueue(
        label: "com.imagebrowser.detail.decode",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// 相邻图片预加载专用队列（串行）。
    /// 与 `decodeQueue` 分开，是为了保证预加载不会拖慢用户当前正在看的那张图的解码；
    /// 串行化则避免快速翻页时堆积大量并发解码。
    private let preloadQueue = DispatchQueue(label: "com.imagebrowser.detail.preload", qos: .utility)

    // 预加载参数
    private let preloadCount = 2 // 预加载前后各2张图片

    /// 是否正在后台解码当前图片（P0-3 修复新增）。
    /// 用于让视图区分「加载中」与「确实加载失败」——解码异步化之后，
    /// 若仍沿用 `fullImage == nil` 作为唯一判据，每次切图都会先闪一下"图片未找到"。
    @Published var isLoadingImage = false

    init() {
        // 初始化处理队列
        setupImageCache()
    }

    // 设置图片缓存
    private func setupImageCache() {
        // 设置缓存限制
        imageCache.countLimit = 20 // 最多缓存20张图片
        imageCache.totalCostLimit = 2000 * 1024 * 1024 // 2000MB内存限制

        // 设置缓存清理策略
        imageCache.evictsObjectsWithDiscardedContent = true
    }


    /// 加载并显示指定图片。
    ///
    /// **P0-3 修复**：原实现在调用线程（主线程）上同步完成
    /// `Data(contentsOf:)` 全量读盘 + 高质量缩放 + 最终锐化 + 相邻预加载。
    /// 而它是由 `ImageDetailView.init` 调用的，`AppDelegate.openDetailWindow` 又是
    /// **先**构造 `ImageDetailView`、**后**创建 `NSWindow`，因此这些重活会在窗口
    /// 存在之前全部跑完——打开大图时表现为窗口迟迟不出现、界面卡死。
    ///
    /// 现在改为三段式：
    /// 1. **主线程**：切换 `imageItem`、试探缓存，命中则立即显示并返回；
    /// 2. **后台**（`decodeQueue`）：读盘 + 解码 + 缩放 + 锐化，完成后写入缓存；
    /// 3. **主线程**：回写 `fullImage` / `isLoadingImage`，若期间已切走则丢弃结果。
    ///
    /// - Parameters:
    ///   - imageItem: 目标图片
    ///   - shouldAdjustWindow: 是否需要按图片尺寸计算窗口大小。
    ///     该计算只依赖 `ImageItem.size`（列表分批上屏前已读好的文件头信息），
    ///     因此保留在调用线程同步完成，使 `onAppear` 中的窗口调整逻辑无需等待解码。
    func loadImage(_ imageItem: ImageItem, shouldAdjustWindow: Bool = true) {
        // 更新当前图片项（主线程，UI 立即切到加载态）
        self.imageItem = imageItem

        // 首先尝试从缓存获取图片
        let cacheKey = imageItem.url.absoluteString as NSString
        if let cachedImage = imageCache.object(forKey: cacheKey) {
            // 缓存命中：立即更新UI，无需异步延迟
            self.fullImage = cachedImage
            self.isLoadingImage = false
            // 预加载相邻图片（已改为后台执行）
            schedulePreload(around: imageItem)
            return
        }

        // P0-3 修复：预加载需要在后台按屏幕尺寸计算窗口大小，而 `NSScreen.main`
        // 是只能在主线程访问的 AppKit API，因此在主线程把屏幕可视区域一次性取好，
        // 随解码 / 预加载任务一起带到后台，后台不再触碰 AppKit。
        let screenVisibleFrame = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)

        // 缓存未命中：先算好窗口大小（纯计算），随后把重活整体丢到后台队列
        let windowSize = shouldAdjustWindow
            ? Self.windowSize(forImageSize: imageItem.size, screenVisibleFrame: screenVisibleFrame)
            : nil

        // 标记进入加载态；此时刻意不清空 fullImage，
        // 让上一张图继续显示直到新图解码完成，避免切图时闪白。
        self.isLoadingImage = true

        // P0-1 线程契约：预加载所需的图片列表必须在主线程取快照，
        // 再随解码任务一起带到后台，后台线程绝不直接读取 AppState。
        let imageListSnapshot = AppState.shared.images

        // P0-3 修复：解码重活整体移到后台队列，主线程立即返回。
        decodeQueue.async { [weak self] in
            guard let self = self else { return }

            let decodedImage: NSImage?
            do {
                let imageData = try self.loadImageDataSynchronously(from: imageItem.url)
                decodedImage = self.createOptimizedImage(from: imageData, targetSize: windowSize)
            } catch {
                decodedImage = nil
            }

            if let decodedImage = decodedImage {
                // NSCache 自身线程安全，可在后台直接写入
                self.imageCache.setObject(decodedImage, forKey: cacheKey, cost: self.cacheCost(of: decodedImage))
            }

            // 回主线程更新 @Published 状态；若期间用户已切换到别的图片，丢弃本次结果
            DispatchQueue.main.async {
                guard self.imageItem?.url == imageItem.url else { return }
                self.fullImage = decodedImage
                self.isLoadingImage = false
            }

            // 无论解码成功与否，都在后台把相邻图片补进缓存（不再占用主线程）
            self.dispatchPreload(around: imageItem, in: imageListSnapshot, screenVisibleFrame: screenVisibleFrame)
        }
    }

    /// 实际的解码位图是逻辑尺寸的 2×，缓存成本必须按位图字节数计算。
    private func cacheCost(of image: NSImage) -> Int {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }

    // 公共方法：切换到指定图片并管理缓存
    func switchToImage(_ imageItem: ImageItem, shouldAdjustWindow: Bool = false) {
        // 加载新图片
        loadImage(imageItem, shouldAdjustWindow: shouldAdjustWindow)
    }



    // 预加载相邻图片（P0-3：由主线程同步执行改为投递到 preloadQueue 后台队列）

    /// 在主线程取好图片列表与屏幕尺寸快照后，把预加载任务投递到后台队列。
    /// **必须在主线程调用**（P0-1 约定：`AppState` 只在主线程访问；
    /// 且 `NSScreen.main` 是主线程专属的 AppKit API）。
    private func schedulePreload(around currentItem: ImageItem) {
        let imageListSnapshot = AppState.shared.images
        let screenVisibleFrame = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        dispatchPreload(around: currentItem, in: imageListSnapshot, screenVisibleFrame: screenVisibleFrame)
    }

    /// 把预加载投递到串行后台队列。列表与屏幕尺寸快照均由主线程取好，
    /// 后台只消费纯数据，不再触碰 `AppState` / AppKit。
    private func dispatchPreload(
        around currentItem: ImageItem,
        in imageListSnapshot: [ImageItem],
        screenVisibleFrame: CGRect
    ) {
        preloadQueue.async { [weak self] in
            self?.preloadAdjacentImages(
                around: currentItem,
                in: imageListSnapshot,
                screenVisibleFrame: screenVisibleFrame
            )
        }
    }

    /// 预加载当前图片前后的相邻图片。
    ///
    /// **P0-3 修复**：本方法现在只在 `preloadQueue` 后台队列上执行，
    /// 因此图片列表与屏幕尺寸都必须以参数形式传入（由主线程取好的快照），
    /// 方法内部不再访问 `AppState`（P0-1 的线程契约）与 `NSScreen`。
    private func preloadAdjacentImages(
        around currentItem: ImageItem,
        in imageList: [ImageItem],
        screenVisibleFrame: CGRect
    ) {
        // 获取当前图片在列表中的索引
        guard let currentIndex = imageList.firstIndex(of: currentItem) else {
            return
        }

        // 计算预加载范围
        let startIndex = max(0, currentIndex - self.preloadCount)
        let endIndex = min(imageList.count - 1, currentIndex + self.preloadCount)

        // 批量预加载图片
        let preloadItems = (startIndex...endIndex)
            .filter { $0 != currentIndex }
            .map { imageList[$0] }
            .filter { self.imageCache.object(forKey: $0.url.absoluteString as NSString) == nil }

        // 在后台队列串行预加载，避免占用主线程
        for imageItem in preloadItems {
            do {
                // 直接使用imageItem中的尺寸信息
                let originalSize = imageItem.size
                // 用主线程传下来的屏幕尺寸做纯计算，避免后台访问 NSScreen.main
                let windowSize = Self.windowSize(
                    forImageSize: originalSize,
                    screenVisibleFrame: screenVisibleFrame
                )

                // 使用优化的数据加载和图片处理
                let imageData = try self.loadImageDataSynchronously(from: imageItem.url)
                if let optimizedImage = self.createOptimizedImage(from: imageData, targetSize: windowSize) {
                    // 存入缓存
                    let cacheKey = imageItem.url.absoluteString as NSString
                    self.imageCache.setObject(optimizedImage, forKey: cacheKey, cost: self.cacheCost(of: optimizedImage))
                }
            } catch {
                // 预加载失败，忽略错误
                print("预加载图片失败: \(imageItem.url.lastPathComponent)")
            }
        }
    }

    private func loadImageDataSynchronously(from url: URL) throws -> Data {
        do {
            // 直接读取图片文件数据
            return try Data(contentsOf: url)
        } catch {
            throw NSError(domain: "ImageLoader", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法加载图片数据: \(error.localizedDescription)"])
        }
    }

    // 从Data创建优化图片的辅助方法
    private func createOptimizedImage(from data: Data, targetSize: CGSize? = nil) -> NSImage? {
        // 使用CGImageSource直接处理数据，避免多次创建NSImage
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            // 如果CGImageSource失败，直接打印错误日志
            print("CGImageSource处理失败，无法创建优化图片")
            return nil
        }

        // 获取原始尺寸信息
        let originalWidth = CGFloat(image.width)
        let originalHeight = CGFloat(image.height)

        // 使用提供的targetSize，如果没有则使用默认大小
        let windowSize = targetSize ?? CGSize(width: 768, height: 768)
        let maxWindowDimension = max(windowSize.width, windowSize.height)

        // 根据窗口大小计算缩放后的尺寸
        let imageMaxDimension = max(originalWidth, originalHeight)
        let scale = maxWindowDimension / imageMaxDimension


        // 计算缩放后的尺寸
        let scaledWidth = Int(originalWidth * scale)
        let scaledHeight = Int(originalHeight * scale)
        let scaledSize = NSSize(width: scaledWidth, height: scaledHeight)

        // 直接使用CGImage进行缩放，避免中间NSImage转换
        guard let resizedImage = resizeCGImage(image, to: scaledSize) else {
            // 缩放失败，直接打印错误日志
            print("CGImage缩放失败，无法创建优化图片")
            return nil
        }

        // 转换为NSImage并应用锐化（使用优化后的GPU加速方法）
        let finalNSImage = NSImage(cgImage: resizedImage, size: scaledSize)
        // ★ 关键：根据 scale 决定实际锐化强度,两个版本 3,1锐化更强, 或者 5,0.5
        //   - 缩小（scale < 1）：沿用现有完整锐化
        //   - 放大（scale > 1）：降低强度，避免过度锐化，目前用固定值
        let smallToBigIntensity: Double = scale > 1.0
            ? 5.0
            : sharpenIntensity

        let smallToBigRadius: Double = scale > 1.0
            // ? max(0.7, min(1, sharpenRadius / sqrt(Double(scale))))
            ? 0.5
            : sharpenRadius

        return finalNSImage.sharpened(intensity: smallToBigIntensity, radius: smallToBigRadius) ?? finalNSImage
    }

    /// 按逻辑显示尺寸生成 2× 的目标位图。
    ///
    /// 采用 CoreGraphics 的高质量插值，在原图解码后的 `CGImage` 上完成一次绘制。
    /// 输出像素是目标点尺寸的 2 倍：Retina 屏可以 1:1 使用，非 Retina 屏
    /// 再由 AppKit 做一次显示缩放，避免直接生成 1× 位图时出现的网纹与发虚。
    private func resizeCGImage(_ cgImage: CGImage, to size: NSSize) -> CGImage? {
        let pixelWidth = Int((size.width * 2).rounded())
        let pixelHeight = Int((size.height * 2).rounded())
        guard pixelWidth > 0, pixelHeight > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        return context.makeImage()
    }

    // 根据图片原始尺寸计算合适的窗口大小
    //
    // **P0-3 修复**：本方法内部访问 `NSScreen.main`（AppKit UI API，只能在主线程调用）。
    // 由于预加载已经移到后台队列，这里把实际计算拆成纯函数
    // `windowSize(forImageSize:screenVisibleFrame:)`，由调用方在主线程先把屏幕尺寸
    // 取好再传进来，避免后台线程触碰 AppKit。
    func calculateWindowSizeForImage(originalSize: CGSize) -> CGSize {
        // 获取屏幕尺寸（主线程）
        guard let screen = NSScreen.main else { return CGSize(width: 1024, height: 768) }
        return Self.windowSize(forImageSize: originalSize, screenVisibleFrame: screen.visibleFrame)
    }

    /// 纯计算：按图片尺寸与屏幕可视区域算出窗口大小。
    /// 不访问任何 AppKit 全局状态，因此可在后台线程安全调用。
    ///
    /// P1-6 回归修复：改为 `static`，使窗口的持有者 `AppDelegate` 也能直接调用它
    /// 在打开时确定窗口尺寸，而不必依赖视图生命周期里的"首次定位"启发式。
    static func windowSize(forImageSize originalSize: CGSize, screenVisibleFrame: CGRect) -> CGSize {
        let screenWidth = screenVisibleFrame.size.width
        let screenHeight = screenVisibleFrame.size.height

        // 计算适合屏幕的最大窗口尺寸，保持图片宽高比
        let maxWindowWidth = screenWidth * 0.95
        let maxWindowHeight = screenHeight * 0.95

        let originalWidth = originalSize.width
        let originalHeight = originalSize.height
        let imageAspectRatio = originalWidth / originalHeight

        // 根据图片宽高比计算窗口尺寸
        var windowWidth: CGFloat
        var windowHeight: CGFloat

        if imageAspectRatio > 1 {
            // 横向图片
            windowWidth = maxWindowWidth
            windowHeight = windowWidth / imageAspectRatio

            // 如果高度超出限制，则以高度为基准重新计算
            if windowHeight > maxWindowHeight {
                windowHeight = maxWindowHeight
                windowWidth = windowHeight * imageAspectRatio
            }
        } else {
            // 竖向图片或正方形图片
            windowHeight = maxWindowHeight
            windowWidth = windowHeight * imageAspectRatio

            // 如果宽度超出限制，则以宽度为基准重新计算
            if windowWidth > maxWindowWidth {
                windowWidth = maxWindowWidth
                windowHeight = windowWidth / imageAspectRatio
            }
        }

        return CGSize(width: windowWidth, height: windowHeight)
    }

    // 根据图片原始尺寸调整窗口大小
    func adjustWindowSizeForImage(window: NSWindow, imageItem: ImageItem) {
        // 获取屏幕尺寸
        guard let screen = NSScreen.main else { return }
        let screenWidth = screen.visibleFrame.size.width
        let screenHeight = screen.visibleFrame.size.height

        // 直接使用imageItem中的尺寸信息
        let originalSize = imageItem.size

        // 使用新的计算方法
        let windowSize = calculateWindowSizeForImage(originalSize: originalSize)

        // 计算居中位置
        let centerX = screen.visibleFrame.origin.x + (screenWidth - windowSize.width) / 2
        let centerY = screen.visibleFrame.origin.y + (screenHeight - windowSize.height) / 2

        // 设置窗口位置和大小
        let newFrame = NSRect(
            x: centerX,
            y: centerY,
            width: windowSize.width,
            height: windowSize.height
        )

        window.setFrame(newFrame, display: true, animate: true)
    }

}

// NSImage锐化扩展（仅在ImageDetailViewModel中使用）
private extension NSImage {
    // P2-18 修复：原先这里有一个 `private static let sharedCIContext`，
    // 现已与 `resizeCGImage` 合并为**文件顶部那一个**共用实例——
    // 两者 options 实际等价（这里原本多出的 `.priorityRequestLow: false` 就是默认值），
    // 现在缩放改走 CoreGraphics，这个 CIContext 只用于最终锐化。

    /// 应用锐化滤镜（优化版本）
    /// - Parameters:
    ///   - intensity: 锐化强度，默认1.2
    ///   - radius: 锐化半径，默认1.0
    /// - Returns: 锐化后的NSImage，失败时返回nil
    func sharpened(intensity: Double = 1.2, radius: Double = 1.0) -> NSImage? {
        guard let cgImage = self.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        let ciImage = CIImage(cgImage: cgImage)

        // 使用现代API创建滤镜
        let sharpenFilter = CIFilter.unsharpMask()
        sharpenFilter.inputImage = ciImage
        sharpenFilter.intensity = Float(intensity)
        sharpenFilter.radius = Float(radius)

        guard let outputImage = sharpenFilter.outputImage else {
            return nil
        }

        // 保留GPU优化：使用共享CIContext进行渲染
        guard let outputCGImage = sharedCIContext.createCGImage(outputImage, from: outputImage.extent) else {
            return nil
        }

        // 将CGImage转换为NSImage
        return NSImage(cgImage: outputCGImage, size: self.size)
    }
}

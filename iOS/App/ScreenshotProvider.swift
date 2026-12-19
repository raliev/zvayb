import Photos
import UIKit

/// The keyboard can't capture the screen, so "voice + screenshot" uses the
/// most recent screenshot the user took (side button + volume up).
enum ScreenshotProvider {
    static var isAuthorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    /// With "selected photos only" new screenshots are invisible to the app.
    static var isLimited: Bool { PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited }

    static func requestAccess() async -> Bool {
        let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return s == .authorized || s == .limited
    }

    /// JPEG of the newest screenshot taken within `maxAge`, downscaled to a
    /// 2000px long edge (readable text, moderate token cost), or nil.
    static func latest(maxAge: TimeInterval) async -> Data? {
        guard isAuthorized else { return nil }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0",
                                        PHAssetMediaSubtype.photoScreenshot.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: .image, options: options).firstObject,
              let created = asset.creationDate, Date().timeIntervalSince(created) <= maxAge else { return nil }

        let request = PHImageRequestOptions()
        request.deliveryMode = .highQualityFormat
        request.resizeMode = .exact
        request.isNetworkAccessAllowed = true
        let image: UIImage? = await withCheckedContinuation { cont in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 2000, height: 2000),
                                                  contentMode: .aspectFit, options: request) { img, _ in
                cont.resume(returning: img)
            }
        }
        return image?.jpegData(compressionQuality: 0.7)
    }
}

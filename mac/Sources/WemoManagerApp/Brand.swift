/// The product's name and identity, in one place.
///
/// To rename the app: change `appName` here and APP_NAME in scripts/build-app.sh,
/// then rebuild. (The data folder, ~/WemoManager, deliberately stays the same so
/// existing saved devices are never lost by a rename.)
enum Brand {
    static let appName = "Wemo Manager"
}

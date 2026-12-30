/// 构建标识：编译时经 `--dart-define=BUILD_COMMIT=<git 哈希>` 传入（云端
/// iOS 构建传 GITHUB_SHA，本地构建传 git 短哈希）；未传时显示 `dev`。
/// 版本号（2.0.0+8）不随每次提交变，诊断包靠它区分"同版本的不同提交"。
const String buildCommitRaw =
    String.fromEnvironment('BUILD_COMMIT', defaultValue: 'dev');

/// 展示用：完整哈希截到 7 位。
String buildCommitLabel() =>
    buildCommitRaw.length > 7 ? buildCommitRaw.substring(0, 7) : buildCommitRaw;

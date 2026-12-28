load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "MixLinkConfigUI",
    module_name = "MixLinkConfigUI",
    srcs = glob(["Sources/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//Reza/MixLinkConfig:MixLinkConfig",
        "//Reza/RGAppGroupIdentifier:RGAppGroupIdentifier",
    ],
    visibility = [
        "//visibility:public",
    ],
)

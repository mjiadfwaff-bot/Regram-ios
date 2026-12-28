load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "MixLinkConfig",
    module_name = "MixLinkConfig",
    srcs = glob(["Sources/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//Reza/RGAppGroupIdentifier:RGAppGroupIdentifier",
    ],
    visibility = [
        "//visibility:public",
    ],
)

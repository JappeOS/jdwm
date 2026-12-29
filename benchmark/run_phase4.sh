#!/usr/bin/env bash
# Run the same workload against a checkout supplied as the first argument.
set -euo pipefail
benchmark_dir=$(cd "$(dirname "$0")" && pwd)
checkout=$(realpath "${1:-$benchmark_dir/..}")
runner=$(mktemp -d)
echo "Profile runner: $runner"
cd "$runner"
flutter create --platforms=linux --project-name jdwm_profile --no-pub .
cp "$checkout/pubspec.lock" pubspec.lock
cp "$benchmark_dir/${2:-phase4.dart}" lib/main.dart
cat >> pubspec.yaml <<YAML

dependency_overrides:
  jdwm:
    path: "$checkout"
  freezed_annotation: ^3.1.0
YAML
sed -i '/^dependencies:$/a\  jdwm: any' pubspec.yaml
flutter pub get --offline
flutter build linux --profile --no-pub
xvfb-run -a env LIBGL_ALWAYS_SOFTWARE=1 build/linux/x64/profile/bundle/jdwm_profile

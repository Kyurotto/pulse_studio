#ifndef RUNNER_APP_VOLUME_CHANNEL_H_
#define RUNNER_APP_VOLUME_CHANNEL_H_

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>

class AppVolumeChannel {
 public:
  explicit AppVolumeChannel(flutter::BinaryMessenger* messenger);
  ~AppVolumeChannel();

  AppVolumeChannel(const AppVolumeChannel&) = delete;
  AppVolumeChannel& operator=(const AppVolumeChannel&) = delete;

 private:
  class Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_APP_VOLUME_CHANNEL_H_

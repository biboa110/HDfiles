[English](README.md) | **简体中文**

# HD Files

一个基于 **hotd0g** PoC 的实验性 iOS 文件管理器。

它可以读写 `/private/var/mobile` 的部分目录，也能通过系统文件选择器授予的
security scope 浏览用户明确选择的文件夹。**写入不能持久**：被系统进程持有的文件
（例如 SpringBoard 的状态文件）会被其所有者重写，即使写入成功并回读一致，也可能
在之后恢复原样。要解决这个问题需要继续研究。本项目是开发者实验品，**不适合普通
用户使用**。

## 打包 IPA

```sh
./build.sh
# → HDFiles.ipa（未签名）

./tools/sign-ipa.sh --ipa HDFiles.ipa \
    --p12 distribution.p12 --password "$P12_PASSWORD" \
    --profile profile.mobileprovision \
    --out HDFiles-signed.ipa
# → HDFiles-signed.ipa（可安装）
```

签名需要付费的 Apple Developer 团队，且描述文件包含
`com.apple.developer.siri`；设备需 iOS 16 或更高。

## 鸣谢

- [lostfnm/hotd0g](https://github.com/lostfnm/hotd0g)
- [kolbicz/WQFiles](https://github.com/kolbicz/WQFiles)

## 许可

GPL-3.0-or-later。

# Build163 RAW 800 万先缩后冲（实验，未认证）
基线 817b7b99bdb4725aabc4c10a316281c45da7c44d，原版固定基准 3bb2c2d2801ff68b92019cf1dbcbb133d60832bc，路线图 13、20、27、32、44、46、47。
A 保留现有 800 万成品面积缩图；B 在真实 LibRaw ACES16 裁切后按相同面积权重（与 makeSourceFrame 一样先 Float32 归一再 widen 到 Double）直接构建目标 Float64 帧；C 使用半像素中心、缩小倍数扩展核宽的 Lanczos3，边界截断并归一，行缓存有界。C 不限幅；可能发生振铃。不是原版 skimage resize 等价认证。三组目标尺寸/现有 JPEG writer 一致。B/C 不读取预览或复用全尺寸密度，完整光学按输入宽高计算像素尺度。保留原版光学源码及回归门槛。
真机：同 RAW、裁切、配方，关闭无种子并行，固定种子 8888。每组重启/重开 RAW 并采用相同预览状态，记录冷/热缓存状态；建议各三次，交换顺序。比较相册保存的 JPEG，检查肤色、阴影/高光过渡、灯缘光晕、发丝、颗粒统计。不同尺寸随机流不保证逐像素相同。反馈 JSON 中 raw_800_group、raw_800_resize、full_optical_admission、save_total，及既有内存/缓存事件；file_ready 不含分享目的地写入。尚无 A15/iOS16.5.1 实测速率或画质。IPA 若发布为 unsigned/unverified，需自行签名。

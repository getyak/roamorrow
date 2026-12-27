# 绘本地图和自动回忆

iPhone 默认打开绘本地图。左右划底部日期或点箭头换日，上划或点摘要打开日记。街道搜索、行程、账号和旅伴仍可打开。桌面保留分栏。绘本使用 WGS84 坐标，历史终点表示最后的观测，缺失路段不补线。

## 采集和回忆

首次使用需主动开启。后台采集需要「始终允许」和后台记录开关。利用现有 iOS 到访、显著位置变化和连续定位回调。系统可暂停、延迟或停止定位。强制退出、关机、首次解锁前以及权限不足时不能保证采集。不会假装记录了空白日期。

普通记录过滤未来时间、乱序和低精度点，稳定停留后降低精度，移动、离开停留或回到前台时恢复。运动中的显式行程保留原采样策略。无周期性后台唤醒。系统回调写入 SQLite 时在同一事务内按 UTC 15 分钟累计定位点、停留与照片，按设备本地日合并。修改、删除、清空轨迹、导入和访客归档都更新本地统计。云同步与以前已作出的选择保持一致。照片仍限授权来源，前台补扫，不依赖后台读相册。

## 地图来源和隐私

空白日使用标注为示例的京都地图。首屏离线示例来自 [OpenFreeMap](https://tiles.openfreemap.org/planet/20261220_080001_pt/14/14371/6489.pbf) 的 14/14371/6489，保留了 building、park、transportation、water 的几何及图层元数据。© [OpenStreetMap contributors](https://www.openstreetmap.org/copyright)，[ODbL](https://opendatacommons.org/licenses/odbl/1-0/)，OpenFreeMap，© OpenMapTiles。随包分发的 KamoRiver.mvt 几何数据按 ODbL 提供。

有自己的记录后，默认在本机画线路，用户可按账号开启真实街区。服务能看到请求瓦片的范围和网络地址。轨迹、照片、停留和账号不作为地图请求参数。底图离线时保留本地记录。绘本用于回顾，方向和道路查询使用标准地图。

## 验收

运行 AutomaticMemoryTests、FootprintEntryTests、FootprintPostcardTests、FootprintReplayTests 和 AccountOnboardingUITests。真机单独测全天锁屏、静止、低电量模式、步行转车、隧道断点、系统回收后唤醒，以及撤销权限和主动暂停。对照同路线参考轨迹和电池用量，模拟器不构成真机续航结论。

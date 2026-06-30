# remac

Windows 下修改网卡 MAC 地址的 PowerShell 工具，支持有线网卡（注册表写入）和 Wi-Fi 网卡（Windows MAC 随机化）。

## 使用方式

### 命令行版（推荐）

```
remac -List                       列出所有物理网卡
remac -Random                     随机生成 MAC（自动选已连接网卡）
remac -Random -Adapter Wi-Fi      指定网卡随机 MAC
remac -Mac 02-AB-CD-EF-12-34      设置指定 MAC
remac -Restore                    还原为硬件原始 MAC
remac -Restore -Adapter 以太网    指定网卡还原
```

### 交互菜单版

```
remac-menu
```

按提示选择网卡和操作。

## 文件说明

| 文件 | 说明 |
|------|------|
| `remac.cmd` | 命令行版入口 |
| `remac.ps1` | 命令行版脚本 |
| `remac-menu.cmd` | 交互菜单版入口 |
| `remac-menu.ps1` | 交互菜单版脚本 |

## 工作原理

- **有线网卡**：写入注册表 `NetworkAddress` 值，重启网卡生效
- **Wi-Fi 网卡**：优先尝试注册表写入，失败则通过 Windows MAC 随机化机制变更

## 要求

- Windows 10/11
- PowerShell 5.1+
- 修改操作需要管理员权限（自动 UAC 提权）

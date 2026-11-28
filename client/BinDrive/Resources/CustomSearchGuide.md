# BinDrive 自定义搜索

自定义搜索完全在本机配置。App 安装包只包含通用运行器；更新不会覆盖此文件夹。没有配置时，文件名和 `in` 正文搜索照常使用。

## 先试一个本机示例

[下载最小示例](https://github.com/w3345137/BinDrive)，解压后按 README 操作。
只使用 macOS 自带工具、不访问网络或 NAS，默认关闭；确认脚本内容后启用。
有误的配置只影响该关键词，不会阻止文件名或 `in` 搜索，搜索页会显示需修正的配置数量。

## 添加搜索

1. 在此文件夹创建 `docs.json`，并创建 `docs/adapter` 可执行程序。
2. 按下面格式填写配置。`enabled` 改成 `true` 才会启用。
3. 运行 `chmod 700 docs/adapter`，在搜索框输入 `docs 查询内容`。

```json
{
  "version": 1,
  "id": "documents",
  "name": "我的文档查询",
  "keyword": "docs",
  "enabled": false,
  "executable": "docs/adapter",
  "arguments": [],
  "minQueryLength": 1,
  "secrets": []
}
```

关键词不区分大小写、不可重复，`in` 保留给正文搜索。程序必须在此文件夹内，可用编译程序或带 shebang 的脚本；运行器不通过 shell 拼接查询。配置修改后下次查询即生效，不需要重启。

## 适配协议

程序从标准输入读取一份 UTF-8 JSON，读到 EOF；向标准输出返回一份 JSON。退出码成功为 0。搜索超时 20 秒，选中动作超时 90 秒；输出最多 1 MB、100 个候选（界面最多显示 40 个）。错误应写到自己的本机日志，不要把凭据写入输出或日志。

搜索请求：
```json
{"version":1,"operation":"search","query":"合同","item":null,"secrets":{}}
```

搜索响应：
```json
{"version":1,"items":[{"id":"unique-id","title":"合同","subtitle":"完整目录或其他说明","actionTitle":"下载","payload":{"documentID":"123"}}]}
```

只有用户点击动作按钮才会再调用程序；搜索不会自动调用动作。无需动作时省略 `actionTitle`。

动作请求包含此前选中的完整 `item` 和 `operation: "action"`。程序自行处理下载或业务操作，成功响应可以返回：
```json
{"version":1,"fileURL":"file:///Users/example/Downloads/document.pdf","message":"下载完成"}
```

`fileURL` 可省略，若返回已存在的本机文件，App 会在 Finder 中显示它。

## 凭据与隐私

不要把密码、令牌写在配置或命令参数里。适配程序可自行使用其登录工具；也可在 `secrets` 中声明 BinDrive 钥匙串分组内已有项目的引用：
```json
[{"name":"authorization","service":"your-service","account":"your-account"}]
```

运行器只在调用时从钥匙串读取引用，并通过标准输入传入 `secrets.authorization`，不会放进命令行、环境变量或 App 安装包。只启用你信任的程序：它拥有当前用户的运行权限，也会收到你明确引用的凭据。不要共享含私人接口和数据的适配文件夹，也不要将它放入应用 Resources 或公开仓库。

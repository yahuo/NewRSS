"""Backend user-facing strings in Simplified Chinese and English."""

STRINGS = {
    "zh-Hans": {
        "article.read_on_newrss": "在 NewRSS 上阅读全文",
        "error.already_subscribed": "已经订阅过了",
        "error.article_not_found": "文章不存在",
        "error.cannot_star_video": "Read Later 存不了视频",
        "error.feed_not_found": "没有找到订阅源",
        "error.invalid_api_key": "API Key 里有无法发送的字符",
        "error.invalid_feed": "不是有效的订阅源",
        "error.invalid_opml": "这个文件不是 OPML 订阅列表",
        "error.invalid_response": "服务器的回复无效",
        "error.invalid_url": "地址无效",
        "error.network": "网络错误",
        "error.no_ai_model": "还没有设置 AI 模型",
        "error.no_model": "还没有填写模型名",
        "error.no_openable_url": "没有可以打开的地址",
        "error.no_server": "先在设置里填写 NewRSS 服务器地址",
        "error.no_star_url": "这篇文章没有可以收藏的地址",
        "error.not_in_read_later": "这篇文章不在 Read Later 里",
        "error.open_failed": "无法打开：{error}",
        "error.read_later_sync": "读不到 Read Later：{error}",
        "error.server_no_reason": "服务器没有说明原因",
        "error.star_failed": "收藏失败：{error}",
        "error.still_saving": "还在收藏中，稍后再试",
        "error.unknown_command": "未知命令",
        "error.unreadable_image": "无法显示这张图片",
        "error.unsupported_language": "不支持的语言",
    },
    "en": {
        "article.read_on_newrss": "Read full article on NewRSS",
        "error.already_subscribed": "Already subscribed",
        "error.article_not_found": "Article not found",
        "error.cannot_star_video": "Videos cannot be saved to Read Later",
        "error.feed_not_found": "No feed found",
        "error.invalid_api_key": "API key contains invalid characters",
        "error.invalid_feed": "Not a valid feed",
        "error.invalid_opml": "Not an OPML subscription list",
        "error.invalid_response": "Invalid response from server",
        "error.invalid_url": "Invalid URL",
        "error.network": "Network error",
        "error.no_ai_model": "AI model is not configured",
        "error.no_model": "Model name is required",
        "error.no_openable_url": "No link to open",
        "error.no_server": "Set the NewRSS server URL in Settings first",
        "error.no_star_url": "This article has no URL to save",
        "error.not_in_read_later": "This article is not in Read Later",
        "error.open_failed": "Could not open: {error}",
        "error.read_later_sync": "Could not read Read Later: {error}",
        "error.server_no_reason": "Server gave no reason",
        "error.star_failed": "Failed to save: {error}",
        "error.still_saving": "Still saving, try again shortly",
        "error.unknown_command": "Unknown command",
        "error.unreadable_image": "Cannot display this image",
        "error.unsupported_language": "Unsupported language",
    },
}


def t(lang, key, **params):
    table = STRINGS.get(lang, STRINGS["en"])
    text = table[key]
    return text.format(**params) if params else text

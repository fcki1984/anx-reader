import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http;

/// Only codes from this catalogue can cross the service boundary. In
/// particular, never persist or forward an upstream error body or URL.
class AiFailure extends FormatException {
  AiFailure(this.code, {bool unverified = false, this.status})
      : super((unverified ? '本次没查到可核实的最新消息。' : '') +
            (description(code) ?? '工具执行失败，请稍后重试。'));
  final String code;
  final int? status;

  static const _services = {
    'agent': '检索子代理',
    'search': '搜索服务',
  };
  static const _reasons = {
    '401': '未接受凭据，请核对密钥。',
    '403': '拒绝访问，请核对凭据或权限。',
    '429': '暂时限流，请稍后再试。',
    '5xx': '暂时不可用，请稍后重试。',
    'timeout': '响应超时，请稍后重试。',
    'network': '连接失败，请检查网络和接口地址。',
    'format': '返回的数据无法读取，请检查接口格式。',
    'failed': '报告生成失败，请稍后重试。',
    'cancelled': '已取消本次生成。',
    'empty': '未返回回复正文，请重试。',
    'http': '请求未被接受，请检查接口地址和配置。',
    'length': '达到输出长度上限，回复未完成。可以继续提问或调整模型输出上限。',
  };
  static const _tools = {
    'model_context_limit': '主模型已达到上下文上限，回复未完成。请缩短材料或选用更大窗口的模型。',
    'agent_context_limit': '检索子代理已达到上下文上限，未能完成检索。',
    'tool_untested': '已获授权，本次未调用，尚未验证。',
    'tool_confirmation': '修改操作需要单独提出并确认，自检时不执行。',
    'tool_external': '自检时不调用其他服务，尚未验证。',
    'tool_budget': '剩余调用次数不足，本批均未执行。',
    'tool_id': '工具调用编号缺失或重复，本批均未执行。',
    'tool_scope': '该项超出本轮授权范围，未执行。',
    'tool_denied': '本轮没有提供该工具，已跳过。',
    'tool_limit': '该工具已达到本轮调用上限，未重复执行。',
    'tool_summary': '已进入答复阶段，没有再次调用工具。',
    'tool_arguments': '工具调用格式有误，本批均未执行。',
    'tool_repeated': '该工具此前执行失败，本次未再执行。请依据已有结果回答。',
    'tool_dependency': '所需的前置查询没有成功，已跳过此操作。',
    'tool_calculator': '无法计算，请检查算式、除数和数值范围。',
    'tool_input': '工具参数或数据范围无效，请核对后重试。',
    'tool_failed': '工具执行失败，请稍后重试。',
    'tool_data_unavailable': '当前资料不可用，请核对目标记录、文件、文字层或读取位置。',
    'search_query': '请提供非空的公开检索词，勿包含私人信息或凭据。未发送本次查询。',
    'search_unverified': '本轮没有取得可核实的联网来源。',
    'search_404': '找不到搜索接口（HTTP 404）。请核对完整路径，Tavily 的默认路径为 /search。',
    'search_405': '搜索地址不接受 POST 请求（HTTP 405）。请核对接口路径，通常是 /search。',
    'search_redirect': '搜索服务要求跳转。为保护密钥，请直接填写最终搜索接口地址。',
  };

  static String? description(Object? code, {String model = '主模型'}) {
    if (code is! String) return null;
    if (_tools.containsKey(code)) return _tools[code];
    final parts = code.split('_');
    if (parts.length != 2) return null;
    final service = parts.first == 'model' ? model : _services[parts.first];
    final reason = _reasons[parts.last];
    return service == null || reason == null ? null : '$service$reason';
  }

  factory AiFailure.httpStatus(String service, int status) {
    if (service == 'search') {
      if (status == 404 || status == 405)
        return AiFailure('search_$status', status: status);
      if (status >= 300 && status < 400)
        return AiFailure('search_redirect', status: status);
    }
    final category = switch (status) {
      401 || 403 || 429 => '$status',
      408 || 504 => 'timeout',
      >= 500 && < 600 => '5xx',
      _ => 'http',
    };
    return AiFailure('${service}_$category', status: status);
  }

  factory AiFailure.upstream(String service, Object error) {
    if (error is AiFailure) {
      // Source selectors return a choice, not a second tool dispatch.
      if (service == 'agent' && error.code.startsWith('tool_')) {
        return AiFailure('agent_format');
      }
      if (service == 'agent' && error.code.startsWith('model_')) {
        return AiFailure(error.code.replaceFirst('model_', 'agent_'),
            status: error.status);
      }
      return error;
    }
    final category = switch (error) {
      TimeoutException() => 'timeout',
      IOException() || http.ClientException() => 'network',
      _ => 'format',
    };
    return AiFailure('${service}_$category');
  }

  Map<String, String> get details => {'code': code, 'message': message};
}

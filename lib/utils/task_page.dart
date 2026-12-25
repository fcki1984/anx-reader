import 'package:flutter/widgets.dart';

/// The home tabs can keep a page mounted on the current route while another
/// tab covers it. Only the visible owner may open the next task dialog.
bool taskPageVisible(BuildContext context) =>
    ModalRoute.of(context)?.isCurrent == true && TickerMode.of(context);

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;
using Windows.ApplicationModel.DataTransfer;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Button daily = new() { HorizontalAlignment = HorizontalAlignment.Stretch };

    async Task ReportsWindow()
    {
        if (dialogOpen || active != null) return;
        dialogOpen = true;
        using var stop = new CancellationTokenSource();
        var token = stop.Token;
        try
        {
            var picker = new CalendarDatePicker { Date = DateTimeOffset.Now, PlaceholderText = Ui.T("选择日期", "Choose Date") };
            var generate = new Button();
            var copy = new Button { Content = Ui.T("复制 Markdown", "Copy Markdown") };
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            buttons.Children.Add(generate);
            buttons.Children.Add(copy);
            var message = new TextBlock { TextWrapping = TextWrapping.Wrap };
            var disclosure = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.75,
                Text = Ui.T($"生成时会将当天的会议标题、项目和纪要发送给 {preferences.Cloud.ProviderName}。没有纪要时发送逐字稿和笔记。按项目分别请求，按量计费。", $"{preferences.Cloud.ProviderName} receives meeting titles, projects and summaries for this day. Transcripts and notes are sent when summaries are missing. One request per project. Usage charges apply.") };
            var content = new StackPanel { Spacing = 12 };
            var body = new StackPanel { Spacing = 12 };
            foreach (var control in new UIElement[] { picker, buttons, disclosure, message, content }) body.Children.Add(control);
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme, Title = Ui.T("每日总结", "Daily Report"), CloseButtonText = Ui.T("完成", "Done"),
                Content = new ScrollViewer { Content = body, MaxHeight = 520 }
            };
            DailyReport? report = null;
            List<Meeting> sources = [];
            string? jump = null;
            void Source(Meeting record)
            {
                var link = new HyperlinkButton { Content = $"{record.LocalDate:t}　{record.Title}" };
                link.Click += (_, _) => { jump = record.Id; dialog.Hide(); };
                content.Children.Add(link);
            }

            void ShowDay()
            {
                content.Children.Clear();
                var date = picker.Date?.Date ?? DateTime.Today;
                sources = library.DailySources(date);
                report = library.Report(date);
                generate.Content = report == null ? Ui.T("生成工作总结", "Generate Report") : Ui.T("重新生成", "Regenerate");
                generate.IsEnabled = sources.Count > 0;
                copy.IsEnabled = report != null;
                message.Text = sources.Count == 0 ? Ui.T("所选日期没有可总结的记录。", "No meetings to summarize for this date.") : Ui.T($"当天共 {sources.Count} 场有文字记录的会议", $"Meetings with text · {sources.Count}");
                if (report == null)
                {
                    foreach (var record in sources) Source(record);
                    return;
                }
                foreach (var project in report.Projects)
                {
                    content.Children.Add(new TextBlock { Text = project.Name, FontSize = 18 });
                    content.Children.Add(new TextBlock { Text = project.Text, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });
                    foreach (var id in project.Meetings)
                        if (library.Get(id) is { } record) Source(record);
                }
            }

            picker.DateChanged += (_, _) => ShowDay();
            copy.Click += (_, _) =>
            {
                if (report == null) return;
                var data = new DataPackage();
                data.SetText(report.Markdown);
                Clipboard.SetContent(data);
            };
            generate.Click += async (_, _) =>
            {
                var date = picker.Date?.Date ?? DateTime.Today;
                var service = CreateCloud();
                var root = library.Root;
                generate.IsEnabled = picker.IsEnabled = false;
                message.Text = Ui.T("正在按项目整理…", "Organizing by project…");
                try
                {
                    var result = await Task.Run(async () =>
                    {
                        using var read = new Library(root, readOnly: true);
                        return await read.MakeReport(date, sources, prompt => service.Converse(prompt, token), token);
                    }, token);
                    if (token.IsCancellationRequested || closed) return;
                    library.Save(result);
                    ShowDay();
                }
                catch (OperationCanceledException) { }
                catch (Exception ex) { if (!token.IsCancellationRequested) message.Text = ex.Message; }
                finally
                {
                    if (!token.IsCancellationRequested) generate.IsEnabled = picker.IsEnabled = true;
                }
            };
            ShowDay();
            await dialog.ShowAsync();
            if (jump != null && !closed) OpenMeeting(jump);
        }
        catch (Exception ex) { if (!closed) status.Text = ex.Message; }
        finally { stop.Cancel(); dialogOpen = false; }
    }
}

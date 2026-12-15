using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly TextBlock details = new() { Opacity = .72, TextWrapping = TextWrapping.Wrap, MaxLines = 2 };
    readonly Button edit = new();
    Button more = null!;
    TaskCompletionSource? savingEdit;

    Grid MeetingHeader()
    {
        var header = new Grid { ColumnSpacing = 10 };
        header.ColumnDefinitions.Add(new());
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var labels = new StackPanel { Spacing = 4 };
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        labels.Children.Add(title);
        labels.Children.Add(details);
        header.Children.Add(labels);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        Grid.SetColumn(actions, 1);
        repair.Click += async (_, _) => await RepairCaptions();
        actions.Children.Add(repair);
        edit.Click += async (_, _) => await EditMeeting();
        actions.Children.Add(edit);
        more = MeetingActions();
        actions.Children.Add(more);
        header.Children.Add(actions);
        return header;
    }

    void UpdateHeader()
    {
        title.Text = Selected?.Title ?? Ui.T("个人会议助手", "Personal Agent");
        mediaRemoved = Selected != null && library.Get(Selected.Id)?.MediaRemovedAt != null;
        more.IsEnabled = Selected != null;
        edit.IsEnabled = Selected != null && Selected.Id != active?.Id;
        details.Text = Selected is { } meeting
            ? $"{meeting.LocalDate:g} · {(meeting.Project.Length > 0 ? meeting.Project : Ui.T("未分类", "Unassigned"))}" +
                (mediaRemoved ? Ui.T(" · 媒体已清理", " · Media removed") : "") +
                (meeting.CalendarLink is { } item ? $"\n{item.Title}　{string.Join("、", item.Attendees)}" : "")
            : "";
    }

    async Task AfterRecording(Meeting record, Cloud? service)
    {
        if (preferences.Calendar)
        {
            try
            {
                var matches = await OutlookCalendar.Matches(record);
                if (closed || library.Get(record.Id) is not { } latest) return;
                if (matches.Count == 1 && latest.CalendarLink == null && preferences.Calendar)
                {
                    record = latest.LinkUnique(matches);
                    library.Save(record);
                    if (active == null && output == null) Load();
                }
                if (matches.Count > 1 && active == null) status.Text = Ui.T("与多个日程重合，可在「编辑」中选择。", "Multiple calendar events overlap. Choose one in Edit.");
            }
            catch (Exception ex) { if (!closed && active == null) status.Text = ex.Message; }
        }
        if (!closed && service?.Settings.Summarize == true) await Summarize(record, service);
    }

    async Task EditCue(Meeting record, Cue original)
    {
        if (dialogOpen) return;
        dialogOpen = true;
        try
        {
            var text = new TextBox { Header = original.Track == null ? Ui.T("笔记", "Note") : Ui.T("原文", "Original"), Text = original.Text,
                AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 140 };
            var translation = new TextBox { Header = Ui.T("译文", "Translation"), Text = original.Translation ?? "",
                AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 140 };
            var name = new TextBox { Header = Ui.T("发言人", "Speaker"), PlaceholderText = Ui.T("留空恢复原标签", "Leave blank to reset"), Text = original.SpeakerName ?? "" };
            var same = new CheckBox { Content = Ui.T("同时修改本次识别流中相同编号的发言人", "Rename this speaker number throughout this stream") };
            var panel = new StackPanel { Spacing = 10 };
            if (original.Track == "system") panel.Children.Add(name);
            if (original.SpeakerSession != null) panel.Children.Add(same);
            panel.Children.Add(text);
            if (original.Track != null) panel.Children.Add(translation);
            panel.Children.Add(new TextBlock { Text = Ui.T("检索和导出会同步更新。已有纪要和日报保持原样。", "Edits update search and exports. Existing summaries and reports stay unchanged."), TextWrapping = TextWrapping.Wrap });
            var dialog = new ContentDialog
            {
                Title = original.Heading, XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme,
                Content = new ScrollViewer { MaxHeight = 450, Content = panel },
                PrimaryButtonText = Ui.T("保存", "Save"), CloseButtonText = Ui.T("取消", "Cancel")
            };
            text.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(text.Text);
            dialog.PrimaryButtonClick += async (sender, e) =>
            {
                var deferral = e.GetDeferral();
                savingEdit = new(TaskCreationOptions.RunContinuationsAsynchronously);
                try
                {
                    var edited = original with
                    {
                        Text = text.Text.Trim(),
                        Translation = string.IsNullOrWhiteSpace(translation.Text) ? null : translation.Text.Trim(),
                        SpeakerName = string.IsNullOrWhiteSpace(name.Text) ? null : name.Text.Trim()
                    };
                    sender.PrimaryButtonText = Ui.T("正在保存…", "Saving…");
                    var changes = await library.CorrectAsync(record.Id, original, edited, same.IsChecked == true);
                    if (Selected?.Id == record.Id)
                    {
                        rows.ApplyCorrections(changes);
                        if (changes.Count > 1)
                        {
                            DisplayPosition(seek.Value);
                            if (output == null || follow.IsChecked != true) transcript.ScrollIntoView(changes[0]);
                        }
                    }
                    if (search.Text.Length > 0) _ = Search(refresh: true);
                    status.Text = Ui.T($"已更新 {changes.Count} 条记录", $"Updated entries · {changes.Count}");
                }
                catch (Exception ex)
                {
                    e.Cancel = true;
                    sender.Title = Ui.T("保存失败 · ", "Save failed · ") + ex.Message;
                    sender.PrimaryButtonText = Ui.T("保存", "Save");
                }
                finally
                {
                    savingEdit.SetResult();
                    savingEdit = null;
                    deferral.Complete();
                }
            };
            await dialog.ShowAsync();
        }
        catch (Exception ex) { if (!closed) status.Text = ex.Message; }
        finally { dialogOpen = false; }
    }

    async Task EditMeeting()
    {
        if (dialogOpen || Selected is not { } meeting || active?.Id == meeting.Id) return;
        dialogOpen = true;
        try
        {
            var name = new TextBox { Header = Ui.T("标题", "Title"), Text = meeting.Title };
            var project = new TextBox { Header = Ui.T("项目", "Project"), Text = meeting.Project };
            var panel = new StackPanel { Spacing = 12 };
            panel.Children.Add(name);
            panel.Children.Add(project);
            var options = new List<CalendarLink>();
            var info = new TextBlock { TextWrapping = TextWrapping.Wrap };
            if (preferences.Calendar && meeting.Finished)
            {
                try { options = await OutlookCalendar.Matches(meeting); }
                catch (Exception ex) { info.Text = ex.Message; }
                if (closed) return;
                if (options.Count == 0 && info.Text.Length == 0) info.Text = Ui.T("没有找到重叠的日程。", "No overlapping events.");
            }
            var linked = meeting.CalendarLink;
            if (linked != null && !options.Any(c => c.Id == linked.Id)) options.Insert(0, linked);
            if (options.Count > 0)
            {
                var picker = new ComboBox { Header = Ui.T("日历关联", "Calendar Event"), HorizontalAlignment = HorizontalAlignment.Stretch };
                picker.Items.Add(Ui.T("不关联", "None"));
                foreach (var item in options) picker.Items.Add(item.ToString());
                picker.SelectedIndex = options.FindIndex(c => c.Id == linked?.Id) + 1;
                var attendees = new TextBlock { Text = string.Join("、", linked?.Attendees ?? []), TextWrapping = TextWrapping.Wrap };
                picker.SelectionChanged += (_, _) =>
                {
                    var previous = linked;
                    linked = picker.SelectedIndex > 0 ? options[picker.SelectedIndex - 1] : null;
                    if (name.Text == previous?.Title || name.Text == meeting.DefaultTitle)
                        name.Text = linked?.Title ?? meeting.DefaultTitle;
                    attendees.Text = string.Join("、", linked?.Attendees ?? []);
                };
                panel.Children.Add(picker);
                panel.Children.Add(attendees);
            }
            if (info.Text.Length > 0) panel.Children.Add(info);
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme, Title = Ui.T("编辑会议", "Edit Meeting"), Content = new ScrollViewer { Content = panel, MaxHeight = 440 },
                PrimaryButtonText = Ui.T("保存", "Save"), CloseButtonText = Ui.T("取消", "Cancel")
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary || closed || library.Get(meeting.Id) is not { } latest) return;
            library.Save(latest with
            {
                Title = name.Text.Trim().Length > 0 ? name.Text.Trim() : linked?.Title ?? meeting.DefaultTitle,
                Project = project.Text.Trim(), CalendarLink = linked
            });
            if (section.Project != null && section.Project != project.Text.Trim()) OpenMeeting(meeting.Id);
            else Load(meeting.Id);
        }
        catch (Exception ex) { if (!closed) status.Text = ex.Message; }
        finally { dialogOpen = false; }
    }
}

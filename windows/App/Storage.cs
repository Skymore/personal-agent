using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.VisualBasic.FileIO;
using PersonalAgent.Core;
using Windows.Storage;
using Windows.System;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly MenuFlyoutItem discard = new();
    bool deleting;
    bool scanning;
    string? pruning;
    bool mediaRemoved;
    MeetingMedia media;
    bool HasMedia => Selected != null && !mediaRemoved && pruning != Selected.Id && (media.Audio || media.Video);

    async Task ShowUsage(TextBlock text)
    {
        try
        {
            var root = library.Root;
            var bytes = await Task.Run(() => MediaBatch.Scan(root).Sum(b => b.Bytes));
            if (!closed) text.Text = Ui.T($"已完成会议的音视频共 {bytes / 1_000_000_000d:0.###} GB", $"Media in completed meetings · {bytes / 1_000_000_000d:0.###} GB");
        }
        catch (Exception ex) { if (!closed) text.Text = ex.Message; }
    }

    async Task EnforceMediaLimit()
    {
        int limit = preferences.MediaLimitGB;
        if (limit <= 0 || scanning) return;
        scanning = true;
        try
        {
            var root = library.Root;
            var batches = await Task.Run(() => MediaBatch.Scan(root));
            foreach (var batch in MediaBatch.Excess(batches, limit * 1_000_000_000L))
            {
                if (closed || quitting || dialogOpen || exporting || preferences.MediaLimitGB != limit ||
                    repairing == batch.Id || draining.Contains(batch.Id) || library.Get(batch.Id) == null ||
                    (Selected?.Id == batch.Id && (output != null || moviePlayer != null))) break;
                pruning = batch.Id;
                Refresh();
                await Task.Run(batch.RemoveFiles);
                if (library.Get(batch.Id) is { } latest)
                    library.Save(latest with { MediaRemovedAt = CalendarLink.Timestamp(DateTimeOffset.UtcNow) });
                if (Selected?.Id == batch.Id) UpdateHeader();
            }
        }
        catch (Exception ex) { if (!closed) status.Text = Ui.T("清理媒体失败 · ", "Media cleanup failed · ") + ex.Message; }
        finally
        {
            scanning = false;
            pruning = null;
            if (!closed) Refresh();
        }
    }

    async Task<bool> ConfirmLimit(int value)
    {
        if (value == 0 || value == preferences.MediaLimitGB) return true;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme, Title = Ui.T("启用自动清理？", "Enable automatic cleanup?"),
            Content = Ui.T($"从下次录制结束起，如果媒体超过 {value} GB，将按时间从最旧的已完成会议开始永久删除音视频。文件不会进入回收站。文字、笔记和纪要会保留。", $"After the next recording, media over {value} GB will be permanently deleted, oldest completed meetings first. Files will bypass the Recycle Bin. Transcripts, notes and summaries are kept."),
            PrimaryButtonText = Ui.T("允许永久清理媒体", "Allow Permanent Media Deletion"), CloseButtonText = Ui.T("取消", "Cancel"), DefaultButton = ContentDialogButton.Close
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    Button MeetingActions()
    {
        var folder = new MenuFlyoutItem();
        folder.Click += async (_, _) =>
        {
            if (Selected == null) return;
            try
            {
                var directory = await StorageFolder.GetFolderFromPathAsync(library.Folder(Selected.Id));
                await Launcher.LaunchFolderAsync(directory);
            }
            catch (Exception ex) { if (!closed) status.Text = ex.Message; }
        };
        discard.Click += async (_, _) => await DiscardMeeting();
        var menu = new MenuFlyout();
        menu.Items.Add(folder);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(discard);
        var button = new Button { Content = new SymbolIcon(Symbol.More), Flyout = menu };
        interfaceChanged += () =>
        {
            folder.Text = Ui.T("打开媒体文件夹", "Open Media Folder");
            AutomationProperties.SetName(button, Ui.T("更多会议操作", "Meeting Actions"));
        };
        return button;
    }

    async Task DiscardMeeting()
    {
        if (dialogOpen || Selected is not { } meeting || !discard.IsEnabled) return;
        dialogOpen = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme, Title = Ui.T("删除这场会议？", "Delete this meeting?"),
                Content = Ui.T($"将「{meeting.Title}」的文件夹交给系统移至回收站。逐字稿、笔记、纪要、搜索索引及引用这场会议的日报和历史问答会永久删除。", $"Move the folder for “{meeting.Title}” to the Recycle Bin. The transcript, notes, summary, search index and any reports and answers citing this meeting will be permanently deleted."),
                PrimaryButtonText = Ui.T("删除会议", "Delete Meeting"), CloseButtonText = Ui.T("取消", "Cancel"), DefaultButton = ContentDialogButton.Close
            };
            dialog.PrimaryButtonClick += async (_, e) =>
            {
                var deferral = e.GetDeferral();
                deleting = true;
                try
                {
                    StopPlayback();
                    ClosePicture();
                    var root = library.Root;
                    await Task.Run(() =>
                    {
                        using var writer = new Library(root);
                        writer.Discard(meeting.Id, path => FileSystem.DeleteDirectory(path, UIOption.OnlyErrorDialogs,
                            RecycleOption.SendToRecycleBin, UICancelOption.ThrowException));
                    });
                    Load();
                    status.Text = Ui.T("已删除会议", "Meeting deleted");
                }
                catch (OperationCanceledException) { status.Text = Ui.T("已取消删除", "Deletion canceled"); }
                catch (Exception ex) { status.Text = Ui.T("删除失败 · ", "Deletion failed · ") + ex.Message; }
                finally { deleting = false; deferral.Complete(); }
            };
            await dialog.ShowAsync();
        }
        finally { dialogOpen = false; }
    }
}

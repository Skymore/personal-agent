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
    readonly MenuFlyoutItem discard = new() { Text = "删除会议…" };
    bool deleting;

    Button MeetingActions()
    {
        var folder = new MenuFlyoutItem { Text = "打开媒体文件夹" };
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
        AutomationProperties.SetName(button, "更多会议操作");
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
                XamlRoot = Content.XamlRoot, Title = "删除这场会议？",
                Content = $"将「{meeting.Title}」的文件夹交给系统移至回收站。逐字稿、笔记、纪要、搜索索引及引用这场会议的日报和历史问答会永久删除。",
                PrimaryButtonText = "删除会议", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close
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
                    status.Text = "已删除会议";
                }
                catch (OperationCanceledException) { status.Text = "已取消删除"; }
                catch (Exception ex) { status.Text = "删除失败 · " + ex.Message; }
                finally { deleting = false; deferral.Complete(); }
            };
            await dialog.ShowAsync();
        }
        finally { dialogOpen = false; }
    }
}

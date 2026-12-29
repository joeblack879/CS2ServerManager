<#
  CS2 Server Manager
  Portable control panel for a Counter-Strike 2 dedicated server.
  Windows PowerShell 5.1, STA, WPF.
  Version 1.1.0
#>
param(
    [switch]$HeadlessTest
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml

# ---------------------------------------------------------------------------
# Source RCON client (TCP). Used only against the local dedicated server.
# ---------------------------------------------------------------------------
$rconSource = @'
using System;
using System.IO;
using System.Net.Sockets;
using System.Text;

public class SourceRconClient : IDisposable
{
    private TcpClient client;
    private NetworkStream stream;
    private int nextId = 1;

    public void Connect(string host, int port, int timeoutMs)
    {
        client = new TcpClient();
        client.NoDelay = true;
        IAsyncResult ar = client.BeginConnect(host, port, null, null);
        if (!ar.AsyncWaitHandle.WaitOne(timeoutMs, false))
        {
            try { client.Close(); } catch { }
            throw new TimeoutException("Timed out connecting to the server RCON port.");
        }
        client.EndConnect(ar);
        client.ReceiveTimeout = timeoutMs;
        client.SendTimeout = timeoutMs;
        stream = client.GetStream();
    }

    public bool Authenticate(string password)
    {
        int id = nextId++;
        SendPacket(id, 3, password ?? "");
        for (int i = 0; i < 6; i++)
        {
            Packet p = ReadPacket();
            if (p.Type == 2)
            {
                return p.Id != -1;
            }
        }
        return false;
    }

    public string Execute(string command)
    {
        int id = nextId++;
        SendPacket(id, 2, command ?? "");

        // CS2 does not answer the Source multi-packet terminator reliably and may
        // stamp the reply with a different request id, so do not key off ids.
        // Read the reply, then stop shortly after the last packet arrives.
        StringBuilder sb = new StringBuilder();
        int originalTimeout = stream.ReadTimeout;
        bool gotAny = false;
        DateTime deadline = DateTime.UtcNow.AddSeconds(4);
        try
        {
            while (DateTime.UtcNow < deadline)
            {
                stream.ReadTimeout = gotAny ? 350 : 3000;
                Packet p;
                try
                {
                    p = ReadPacket();
                }
                catch (IOException)
                {
                    break;
                }
                catch (SocketException)
                {
                    break;
                }
                gotAny = true;
                if (IsPrintable(p.Body))
                {
                    sb.Append(p.Body);
                }
            }
        }
        finally
        {
            try { stream.ReadTimeout = originalTimeout; } catch { }
        }
        return sb.ToString();
    }

    private static bool IsPrintable(string body)
    {
        if (string.IsNullOrEmpty(body)) return false;
        foreach (char c in body)
        {
            if (c == '\n' || c == '\r' || c == '\t') continue;
            if (c < ' ') return false;
        }
        return true;
    }

    private void SendPacket(int id, int type, string body)
    {
        byte[] bodyBytes = Encoding.UTF8.GetBytes(body ?? "");
        int size = 4 + 4 + bodyBytes.Length + 2;
        byte[] packet = new byte[4 + size];
        WriteInt(packet, 0, size);
        WriteInt(packet, 4, id);
        WriteInt(packet, 8, type);
        Buffer.BlockCopy(bodyBytes, 0, packet, 12, bodyBytes.Length);
        packet[12 + bodyBytes.Length] = 0;
        packet[13 + bodyBytes.Length] = 0;
        stream.Write(packet, 0, packet.Length);
        stream.Flush();
    }

    private Packet ReadPacket()
    {
        byte[] sizeBuf = ReadExact(4);
        int size = BitConverter.ToInt32(sizeBuf, 0);
        if (size < 10 || size > 4 * 1024 * 1024)
        {
            throw new IOException("Unexpected RCON packet size: " + size);
        }
        byte[] rest = ReadExact(size);
        Packet p = new Packet();
        p.Id = BitConverter.ToInt32(rest, 0);
        p.Type = BitConverter.ToInt32(rest, 4);
        int bodyLen = size - 8;
        if (bodyLen >= 2)
        {
            bodyLen -= 2;
        }
        if (bodyLen < 0) bodyLen = 0;
        p.Body = Encoding.UTF8.GetString(rest, 8, bodyLen);
        return p;
    }

    private byte[] ReadExact(int count)
    {
        byte[] buf = new byte[count];
        int off = 0;
        while (off < count)
        {
            int n = stream.Read(buf, off, count - off);
            if (n <= 0)
            {
                throw new IOException("RCON connection closed.");
            }
            off += n;
        }
        return buf;
    }

    private static void WriteInt(byte[] buf, int offset, int value)
    {
        byte[] b = BitConverter.GetBytes(value);
        Buffer.BlockCopy(b, 0, buf, offset, 4);
    }

    public void Dispose()
    {
        try { if (stream != null) stream.Dispose(); } catch { }
        try { if (client != null) client.Close(); } catch { }
    }

    private class Packet
    {
        public int Id;
        public int Type;
        public string Body;
    }
}
'@

if (-not ('SourceRconClient' -as [type])) {
    Add-Type -TypeDefinition $rconSource -Language CSharp
}

# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------
# Portable: the manager lives in its own folder. The dedicated server defaults to
# .\cs2-server beside the app. An existing install (game\bin\win64\cs2.exe) is
# detected in the manager folder or its parent so current users are not forced
# to reinstall. No drive letter is assumed.
$script:AppVersion = '1.1.0'
$script:ManagerDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($script:ManagerDir)) { $script:ManagerDir = (Get-Location).Path }
$script:RootDir = $script:ManagerDir
if (-not (Test-Path -LiteralPath (Join-Path $script:RootDir 'game\bin\win64\cs2.exe'))) {
    $parentDir = Split-Path -Parent $script:RootDir
    $beside = Join-Path $script:ManagerDir 'cs2-server'
    if (Test-Path -LiteralPath (Join-Path $beside 'game\bin\win64\cs2.exe')) {
        $script:RootDir = $beside
    } elseif ($parentDir -and (Test-Path -LiteralPath (Join-Path $parentDir 'game\bin\win64\cs2.exe'))) {
        $script:RootDir = $parentDir
    } elseif (-not (Test-Path -LiteralPath (Join-Path $script:RootDir 'game'))) {
        $script:RootDir = $beside
    }
}
$script:ExePath      = Join-Path $script:RootDir 'game\bin\win64\cs2.exe'
$script:CfgRoot      = Join-Path $script:RootDir 'server.cfg'
$script:CfgGameDir   = Join-Path $script:RootDir 'game\csgo\cfg'
$script:CfgGame      = Join-Path $script:CfgGameDir 'server.cfg'
$script:SettingsPath = Join-Path $script:ManagerDir 'manager-settings.json'
$script:UpdateBat    = Join-Path $script:ManagerDir 'update-cs2-server.bat'
$script:RconHost     = '127.0.0.1'
$script:GamePort     = 27015
$script:RconPort     = 27015
$script:FallbackIp   = '127.0.0.1'
$script:SteamCmdDirSetting = '.\steamcmd'
$script:ServerDirSetting = '.\cs2-server'
$script:Gslt = ''
$script:NetworkMode = 'Private'

$script:ModeMap = @{
    'Deathmatch (deathmatch)'   = 'deathmatch'
    'Competitive (competitive)' = 'competitive'
    'Casual (casual)'           = 'casual'
    'Wingman (wingman)'         = 'wingman'
}
$script:MapMap = @{
    'Dust II (de_dust2)'     = 'de_dust2'
    'Mirage (de_mirage)'     = 'de_mirage'
    'Inferno (de_inferno)'   = 'de_inferno'
    'Nuke (de_nuke)'         = 'de_nuke'
    'Ancient (de_ancient)'   = 'de_ancient'
    'Anubis (de_anubis)'     = 'de_anubis'
    'Vertigo (de_vertigo)'   = 'de_vertigo'
    'Overpass (de_overpass)' = 'de_overpass'
    'Office (cs_office)'     = 'cs_office'
    'Italy (cs_italy)'       = 'cs_italy'
}

# ---------------------------------------------------------------------------
# XAML
# ---------------------------------------------------------------------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CS2 Server Manager 1.1.0"
        Width="1280" Height="940"
        MinWidth="1240" MinHeight="900"
        WindowStartupLocation="CenterScreen"
        Background="#12151C"
        FontFamily="Segoe UI"
        Foreground="#E5E7EB"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True">
  <Window.Resources>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#1B202B"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="12"/>
      <Setter Property="Padding" Value="16"/>
    </Style>
    <Style TargetType="TextBlock">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="Muted" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="FieldLabel" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Margin" Value="0,0,0,4"/>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#12151C"/>
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,6"/>
      <Setter Property="CaretBrush" Value="#DE9B35"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="6">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Margin" Value="0,6,0,0"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="Background" Value="#252C3A"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,7"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="8"
                    Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.88"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.75"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="GreenBtn" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#22C55E"/>
      <Setter Property="BorderBrush" Value="#22C55E"/>
      <Setter Property="Foreground" Value="#06210F"/>
    </Style>
    <Style x:Key="RedBtn" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#EF4444"/>
      <Setter Property="BorderBrush" Value="#EF4444"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
    </Style>
    <Style x:Key="BlueBtn" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#3B82F6"/>
      <Setter Property="BorderBrush" Value="#3B82F6"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
    </Style>
    <Style x:Key="GoldBtn" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#DE9B35"/>
      <Setter Property="BorderBrush" Value="#DE9B35"/>
      <Setter Property="Foreground" Value="#1A1206"/>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="Background" Value="#12151C"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <ToggleButton Focusable="False" ClickMode="Press"
                            IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border Background="#12151C" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="6">
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition/>
                          <ColumnDefinition Width="28"/>
                        </Grid.ColumnDefinitions>
                        <Path Grid.Column="1" HorizontalAlignment="Center" VerticalAlignment="Center"
                              Data="M 0 0 L 4 4 L 8 0" Stroke="#9CA3AF" StrokeThickness="1.6"/>
                      </Grid>
                    </Border>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter IsHitTestVisible="False" Margin="10,6,30,6"
                                VerticalAlignment="Center"
                                Content="{TemplateBinding SelectionBoxItem}"
                                ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                ContentTemplateSelector="{TemplateBinding ItemTemplateSelector}"/>
              <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                <Border Background="#1B202B" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="6" Margin="0,4,0,0"
                        MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}"
                        MaxHeight="380">
                  <ScrollViewer>
                    <ItemsPresenter/>
                  </ScrollViewer>
                </Border>
              </Popup>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Padding" Value="10,6"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBoxItem">
            <Border x:Name="bd" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}" CornerRadius="4" Margin="3,1">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#2A3142"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#3A3324"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="TabControl">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TabControl">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>
              <TabPanel Grid.Row="0" IsItemsHost="True" Margin="0,0,0,0"/>
              <ContentPresenter Grid.Row="1" ContentSource="SelectedContent"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="TabItem">
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TabItem">
            <Border x:Name="tabBd" Background="#1B202B" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="16,7" Margin="0,0,8,0">
              <ContentPresenter ContentSource="Header" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="tabBd" Property="Background" Value="#DE9B35"/>
                <Setter TargetName="tabBd" Property="BorderBrush" Value="#DE9B35"/>
                <Setter Property="Foreground" Value="#1A1206"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="tabBd" Property="BorderBrush" Value="#DE9B35"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <DataTemplate x:Key="MapThumbTemplate">
      <StackPanel Orientation="Horizontal">
        <Border Width="64" Height="36" CornerRadius="4" Background="#0E1117" Margin="0,0,8,0" ClipToBounds="True">
          <Grid>
            <Image Stretch="UniformToFill" Source="{Binding ToolTip, RelativeSource={RelativeSource AncestorType={x:Type ComboBoxItem}}}"/>
          </Grid>
        </Border>
        <TextBlock Text="{Binding}" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
    </DataTemplate>

    <DataTemplate x:Key="MapListThumbTemplate">
      <DockPanel LastChildFill="True">
        <Border DockPanel.Dock="Left" Width="64" Height="36" CornerRadius="4" Background="#0E1117" Margin="0,0,10,0" ClipToBounds="True">
          <Grid>
            <Image Stretch="UniformToFill" Source="{Binding ToolTip, RelativeSource={RelativeSource AncestorType={x:Type ListBoxItem}}}"/>
          </Grid>
        </Border>
        <Border DockPanel.Dock="Right" Background="#252C3A" BorderBrush="#3A4358" BorderThickness="1" CornerRadius="8" Padding="8,1" Margin="8,0,4,0" VerticalAlignment="Center">
          <TextBlock Text="{Binding badge}" FontSize="11" Foreground="#C4CAD6"/>
        </Border>
        <TextBlock Text="{Binding title}" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" FontSize="13"/>
      </DockPanel>
    </DataTemplate>
    <Style TargetType="ListBoxItem">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Padding" Value="6,3"/>
      <Setter Property="Margin" Value="2,1"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="bd" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}" CornerRadius="4">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#2A3142"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#3A3324"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="Slider">
      <Setter Property="Margin" Value="0,6,0,0"/>
    </Style>
  </Window.Resources>

  <Grid Margin="14">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- Header -->
    <Border Grid.Row="0" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="14,8">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" VerticalAlignment="Center">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="CS2 Server Manager" FontSize="20" FontWeight="SemiBold" Foreground="#F3F4F6" VerticalAlignment="Center"/>
            <Border x:Name="BadgeBorder" CornerRadius="11" Padding="10,3" Margin="12,0,0,0" VerticalAlignment="Center" Background="#2A3142" BorderBrush="#3A4358" BorderThickness="1">
              <TextBlock x:Name="TxtStatus" Text="STOPPED" FontWeight="Bold" FontSize="12" Foreground="#9CA3AF"/>
            </Border>
          </StackPanel>
          <StackPanel Orientation="Horizontal" Margin="0,6,0,0">
            <TextBlock x:Name="TxtLocalConnect" Text="This PC: connect localhost:27015" VerticalAlignment="Center" FontFamily="Consolas" FontSize="12"/>
            <Button x:Name="BtnCopyLocal" Content="Copy" Margin="8,0,16,0" Padding="8,2" FontSize="12"/>
            <TextBlock x:Name="TxtLanConnect" Text="Other PCs (LAN): connect 127.0.0.1:27015" VerticalAlignment="Center" FontFamily="Consolas" FontSize="12"/>
            <Button x:Name="BtnCopyLan" Content="Copy" Margin="8,0,0,0" Padding="8,2" FontSize="12"/>
          </StackPanel>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="16,0,0,0">
          <Button x:Name="BtnStart" Content="Start Server" Style="{StaticResource GreenBtn}" Margin="0,0,8,0" MinWidth="112" Height="34"/>
          <Button x:Name="BtnStop" Content="Stop Server" Style="{StaticResource RedBtn}" Margin="0,0,8,0" MinWidth="112" Height="34"/>
          <Button x:Name="BtnRestart" Content="Restart Server" Style="{StaticResource BlueBtn}" Margin="0,0,8,0" MinWidth="122" Height="34"/>
          <Button x:Name="BtnUpdate" Content="Update CS2" Margin="0,0,8,0" MinWidth="100" Height="34"/>
          <Button x:Name="BtnOpenFolder" Content="Open Folder" MinWidth="104" Height="34"/>
        </StackPanel>
      </Grid>
    </Border>

    <!-- Tabs -->
    <TabControl x:Name="MainTabs" Grid.Row="2" Background="Transparent" BorderThickness="0">
      <TabItem Header="Server &amp; Live Match">
        <Grid Margin="0,8,0,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="98"/>
          </Grid.RowDefinitions>

          <Grid Grid.Row="0" Margin="0,0,0,10">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="390"/>
              <ColumnDefinition Width="10"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <!-- Left: settings -->
            <Border Grid.Column="0" Style="{StaticResource Card}" Padding="14,12">
              <Grid>
                <Grid.RowDefinitions>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Text="Match Settings" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,8"/>

                <StackPanel Grid.Row="1" Margin="0,0,0,8">
                  <TextBlock Text="Server Name" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtHostname" Text="CS2 LAN Server"/>
                </StackPanel>

                <Grid Grid.Row="2" Margin="0,0,0,8">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="8"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                  </Grid.RowDefinitions>
                  <StackPanel Grid.Row="0" Grid.Column="0" Margin="0,0,0,8">
                    <TextBlock Text="Game Mode" Style="{StaticResource FieldLabel}"/>
                    <ComboBox x:Name="CmbMode">
                      <ComboBoxItem Content="Deathmatch (deathmatch)" IsSelected="True"/>
                      <ComboBoxItem Content="Competitive (competitive)"/>
                      <ComboBoxItem Content="Casual (casual)"/>
                      <ComboBoxItem Content="Wingman (wingman)"/>
                    </ComboBox>
                  </StackPanel>
                  <StackPanel Grid.Row="0" Grid.Column="2" Margin="0,0,0,8">
                    <TextBlock Text="Bot Count" Style="{StaticResource FieldLabel}"/>
                    <ComboBox x:Name="CmbBots">
                      <ComboBoxItem Content="0"/>
                      <ComboBoxItem Content="2"/>
                      <ComboBoxItem Content="4"/>
                      <ComboBoxItem Content="6"/>
                      <ComboBoxItem Content="8"/>
                      <ComboBoxItem Content="10" IsSelected="True"/>
                      <ComboBoxItem Content="12"/>
                      <ComboBoxItem Content="14"/>
                      <ComboBoxItem Content="16"/>
                      <ComboBoxItem Content="18"/>
                      <ComboBoxItem Content="20"/>
                    </ComboBox>
                  </StackPanel>
                  <StackPanel Grid.Row="1" Grid.Column="0">
                    <TextBlock Text="Bot Difficulty" Style="{StaticResource FieldLabel}"/>
                    <ComboBox x:Name="CmbDifficulty">
                      <ComboBoxItem Content="0 - Easy"/>
                      <ComboBoxItem Content="1 - Normal" IsSelected="True"/>
                      <ComboBoxItem Content="2 - Hard"/>
                      <ComboBoxItem Content="3 - Expert"/>
                    </ComboBox>
                  </StackPanel>
                </Grid>

                <WrapPanel Grid.Row="3" Margin="0,0,0,8">
                  <CheckBox x:Name="ChkFfa" Content="Free-For-All" Margin="0,2,14,2" ToolTip="Free-For-All (everyone is enemy)"/>
                  <CheckBox x:Name="ChkArmor" Content="Free Armor + Helmet" IsChecked="True" Margin="0,2,14,2"/>
                  <CheckBox x:Name="ChkCheats" Content="Practice / Cheats" Margin="0,2,0,2" ToolTip="Practice / Cheats (sv_cheats 1)"/>
                </WrapPanel>

                <DockPanel Grid.Row="4">
                  <Button x:Name="BtnSave" DockPanel.Dock="Left" Content="Save Settings" Style="{StaticResource GoldBtn}" MinWidth="132" Height="32"/>
                  <TextBlock Text="Writes server.cfg and keeps the RCON password." Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="10,0,0,0" TextWrapping="Wrap"/>
                </DockPanel>
              </Grid>
            </Border>

            <!-- Right: live controls -->
            <Border Grid.Column="2" Style="{StaticResource Card}" Padding="14,12">
              <Grid>
                <Grid.RowDefinitions>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Text="Live Match &amp; Fun Controls" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,8"/>

                <UniformGrid Grid.Row="1" Columns="5" Margin="0,0,0,6">
                  <Button x:Name="BtnSwitchMap" Content="Load Selected Map" Style="{StaticResource BlueBtn}" Margin="0,0,6,6" Height="32"/>
                  <Button x:Name="BtnRestartMatch" Content="Restart Match" Style="{StaticResource BlueBtn}" Margin="0,0,6,6" Height="32"/>
                  <Button x:Name="BtnEndWarmup" Content="End Warmup" Margin="0,0,6,6" Height="32"/>
                  <Button x:Name="BtnKickBots" Content="Kick Bots" Margin="0,0,6,6" Height="32"/>
                  <Button x:Name="BtnApplyLive" Content="Apply Bots &amp; FFA" Style="{StaticResource GoldBtn}" Margin="0,0,0,6" Height="32" ToolTip="Apply Bot &amp; FFA Settings Live"/>
                  <Button x:Name="BtnBotT" Content="+ Bot T" Margin="0,0,6,0" Height="32"/>
                  <Button x:Name="BtnBotCT" Content="+ Bot CT" Margin="0,0,6,0" Height="32"/>
                  <Button x:Name="BtnXray" Content="X-Ray: OFF" Margin="0,0,6,0" Height="32" FontWeight="SemiBold" ToolTip="X-Ray Through Walls"/>
                  <Button x:Name="BtnSlam" Content="SLAMs: OFF" Margin="0,0,6,0" Height="32" FontWeight="SemiBold" ToolTip="SLAM Tripmines"/>
                </UniformGrid>

                <Grid Grid.Row="2" Margin="0,2,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="12"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <Border Grid.Column="0" Background="#161A23" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="10,8">
                    <StackPanel>
                      <DockPanel>
                        <TextBlock Text="Gravity" FontWeight="SemiBold" Foreground="#DE9B35"/>
                        <Border DockPanel.Dock="Right" Background="#2A2418" CornerRadius="8" Padding="8,1" HorizontalAlignment="Right">
                          <TextBlock x:Name="TxtGravityValue" Text="800 (Normal)" FontSize="12" FontWeight="SemiBold" Foreground="#F3D7A1"/>
                        </Border>
                      </DockPanel>
                      <Slider x:Name="SldGravity" Minimum="100" Maximum="1200" Value="800" TickFrequency="10" IsSnapToTickEnabled="True" SmallChange="10" LargeChange="50" Margin="0,4,0,2"/>
                      <WrapPanel>
                        <Button x:Name="BtnGravMoon" Content="200 Moon" Margin="0,0,4,4" Padding="7,3" FontSize="11"/>
                        <Button x:Name="BtnGravScout" Content="230 Scoutsman" Style="{StaticResource BlueBtn}" Margin="0,0,4,4" Padding="7,3" FontSize="11" ToolTip="230 Flying Scoutsman"/>
                        <Button x:Name="BtnGravLow" Content="400 Low" Margin="0,0,4,4" Padding="7,3" FontSize="11"/>
                        <Button x:Name="BtnGravNormal" Content="800 Normal" Style="{StaticResource GreenBtn}" Margin="0,0,4,4" Padding="7,3" FontSize="11"/>
                        <Button x:Name="BtnApplyGravity" Content="Apply Gravity" Style="{StaticResource GoldBtn}" Margin="0,0,0,4" Padding="7,3" FontSize="11" ToolTip="Apply Gravity Live"/>
                      </WrapPanel>
                    </StackPanel>
                  </Border>
                  <Border Grid.Column="2" Background="#161A23" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="10,8">
                    <StackPanel>
                      <DockPanel>
                        <TextBlock Text="Player Speed" FontWeight="SemiBold" Foreground="#DE9B35"/>
                        <Border DockPanel.Dock="Right" Background="#2A2418" CornerRadius="8" Padding="8,1" HorizontalAlignment="Right">
                          <TextBlock x:Name="TxtSpeedValue" Text="1.0x (Normal)" FontSize="12" FontWeight="SemiBold" Foreground="#F3D7A1"/>
                        </Border>
                      </DockPanel>
                      <Slider x:Name="SldSpeed" Minimum="0.5" Maximum="3.0" Value="1.0" TickFrequency="0.1" IsSnapToTickEnabled="True" SmallChange="0.1" LargeChange="0.5" Margin="0,4,0,2"/>
                      <WrapPanel>
                        <Button x:Name="BtnSpeedSlow" Content="0.7x" Margin="0,0,4,4" Padding="7,3" FontSize="11" ToolTip="0.7x Slow"/>
                        <Button x:Name="BtnSpeedNormal" Content="1.0x" Style="{StaticResource GreenBtn}" Margin="0,0,4,4" Padding="7,3" FontSize="11" ToolTip="Normal (1.0x)"/>
                        <Button x:Name="BtnSpeedFast" Content="1.5x" Margin="0,0,4,4" Padding="7,3" FontSize="11" ToolTip="1.5x Fast"/>
                        <Button x:Name="BtnSpeedTurbo" Content="2.0x" Style="{StaticResource BlueBtn}" Margin="0,0,4,4" Padding="7,3" FontSize="11" ToolTip="2.0x Turbo"/>
                        <Button x:Name="BtnSpeedMax" Content="3.0x" Margin="0,0,4,4" Padding="7,3" FontSize="11"/>
                        <Button x:Name="BtnApplySpeed" Content="Apply Speed" Style="{StaticResource GoldBtn}" Margin="0,0,0,4" Padding="7,3" FontSize="11" ToolTip="Apply Player Speed Live"/>
                      </WrapPanel>
                    </StackPanel>
                  </Border>
                </Grid>

                <Grid Grid.Row="3" Margin="0,8,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="RCON" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                  <TextBox x:Name="TxtCommand" Grid.Column="1" FontFamily="Consolas"/>
                  <Button x:Name="BtnSend" Grid.Column="2" Content="Send" Style="{StaticResource BlueBtn}" Margin="8,0,0,0" MinWidth="76" Height="32"/>
                </Grid>
              </Grid>
            </Border>
          </Grid>

          <!-- Unified Maps section -->
          <Border Grid.Row="1" Style="{StaticResource Card}" Padding="12,10" Margin="0,0,0,10">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="12"/>
                <ColumnDefinition Width="340"/>
              </Grid.ColumnDefinitions>
              <Grid Grid.Column="0">
                <Grid.RowDefinitions>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="*"/>
                  <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <Grid Grid.Row="0" Margin="0,0,0,8">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="168"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Grid.Column="0" Text="Maps" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" VerticalAlignment="Center"/>
                  <TextBlock x:Name="TxtWorkshopCount" Grid.Column="1" Text="" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="10,0,12,0"/>
                  <StackPanel x:Name="MapCategoryTabs" Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnCatAll" FontSize="12" Content="All" Tag="all" Margin="0,0,6,0" Padding="8,4"/>
                    <Button x:Name="BtnCatOriginal" FontSize="12" Content="Original CS2" Tag="original" Margin="0,0,6,0" Padding="8,4"/>
                    <Button x:Name="BtnCatWorkshop" FontSize="12" Content="Workshop CS2" Tag="workshop" Margin="0,0,6,0" Padding="8,4"/>
                    <Button x:Name="BtnCatHl2dm" FontSize="12" Content="Workshop HL2DM" Tag="hl2dm" Margin="0,0,6,0" Padding="8,4"/>
                    <Button x:Name="BtnCatVersus" FontSize="12" Content="Versus" Tag="versus" Margin="0,0,6,0" Padding="8,4"/>
                  </StackPanel>
                  <TextBox x:Name="TxtMapSearch" Grid.Column="4" Height="30" VerticalAlignment="Center" ToolTip="Type to filter maps by name or Workshop ID"/>
                </Grid>

                <ListBox x:Name="LstMaps" Grid.Row="1" Margin="0,0,0,8"
                         Background="#12151C" BorderBrush="#2A3142" BorderThickness="1"
                         Foreground="#E5E7EB" ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>

                <Border Grid.Row="2" Background="#161A23" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="8,6">
                  <Grid>
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="Auto"/>
                      <ColumnDefinition Width="1.2*"/>
                      <ColumnDefinition Width="8"/>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="8"/>
                      <ColumnDefinition Width="Auto"/>
                      <ColumnDefinition Width="6"/>
                      <ColumnDefinition Width="Auto"/>
                      <ColumnDefinition Width="6"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Text="Workshop" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="2,0,8,0"/>
                    <TextBox x:Name="TxtWorkshopId" Grid.Column="1" FontFamily="Consolas" ToolTip="Add Workshop map: URL or ID"/>
                    <TextBox x:Name="TxtWorkshopLabel" Grid.Column="3" ToolTip="Label / Name (optional)"/>
                    <Button x:Name="BtnSaveWorkshop" Grid.Column="5" Content="Save Map" MinWidth="84" Height="30" Padding="10,3"/>
                    <Button x:Name="BtnRemoveWorkshop" Grid.Column="7" Content="Remove" MinWidth="76" Height="30" Padding="10,3"/>
                    <Button x:Name="BtnScanWorkshop" Grid.Column="9" Content="Scan Steam" MinWidth="92" Height="30" Padding="10,3"/>
                  </Grid>
                </Border>
              </Grid>

              <!-- Shared map preview -->
              <Border x:Name="MapPreviewCard" Grid.Column="2" Background="#12151C" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="8">
                <DockPanel>
                  <Button x:Name="BtnLoadMap" DockPanel.Dock="Bottom" Content="Load Map" Style="{StaticResource GoldBtn}" Height="36" Margin="0,8,0,0" FontSize="14"/>
                  <StackPanel DockPanel.Dock="Bottom" Margin="2,8,2,0">
                    <TextBlock x:Name="TxtMapPreviewCaption" Text="Map preview" FontSize="14" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                    <TextBlock x:Name="TxtMapPreviewSub" Text="" Style="{StaticResource Muted}" FontSize="11" TextTrimming="CharacterEllipsis"/>
                  </StackPanel>
                  <Border CornerRadius="6" Background="#0E1117" ClipToBounds="True">
                    <Grid>
                      <Image x:Name="ImgMapPreview" Stretch="UniformToFill"/>
                      <TextBlock x:Name="TxtMapPreviewMissing" Text="" Style="{StaticResource Muted}" HorizontalAlignment="Center" VerticalAlignment="Center" TextWrapping="Wrap" TextAlignment="Center" Margin="10,0"/>
                    </Grid>
                  </Border>
                </DockPanel>
              </Border>
            </Grid>
          </Border>

          <Border Grid.Row="2" Style="{StaticResource Card}" Padding="10,8">
            <DockPanel>
              <TextBlock DockPanel.Dock="Top" Text="Console / Activity Log" FontSize="12" FontWeight="SemiBold" Foreground="#DE9B35" Margin="2,0,0,4"/>
              <TextBox x:Name="TxtLog"
                       FontFamily="Consolas" FontSize="12"
                       IsReadOnly="True"
                       TextWrapping="Wrap"
                       VerticalScrollBarVisibility="Auto"
                       HorizontalScrollBarVisibility="Disabled"
                       Background="#0E1117"
                       BorderThickness="0"
                       AcceptsReturn="True"/>
            </DockPanel>
          </Border>
        </Grid>
      </TabItem>
      <TabItem Header="Weapons, Grenades &amp; Gravity">
        <Grid Margin="0,10,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="1.05*"/>
            <ColumnDefinition Width="12"/>
            <ColumnDefinition Width="0.95*"/>
          </Grid.ColumnDefinitions>

          <!-- Left column -->
          <ScrollViewer Grid.Column="0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <StackPanel Margin="0,0,6,0">
              <Border Style="{StaticResource Card}" Margin="0,0,0,12">
                <StackPanel>
                  <TextBlock Text="Quick Mode Presets" FontSize="16" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,4"/>
                  <TextBlock x:Name="TxtFunPreset" Text="Current preset: Standard (All Weapons)" Style="{StaticResource Muted}" Margin="0,0,0,10"/>
                  <WrapPanel>
                    <Button x:Name="BtnPresetStandard" Content="Standard (All Weapons)" Style="{StaticResource GreenBtn}" Margin="0,0,8,8" MinWidth="170"/>
                    <Button x:Name="BtnPresetDeagle" Content="Desert Eagle Only" Style="{StaticResource GoldBtn}" Margin="0,0,8,8" MinWidth="150"/>
                    <Button x:Name="BtnPresetAwp" Content="AWP Only" Style="{StaticResource GoldBtn}" Margin="0,0,8,8" MinWidth="110"/>
                    <Button x:Name="BtnPresetScout" Content="Flying Scoutsman" Style="{StaticResource BlueBtn}" Margin="0,0,8,8" MinWidth="150"/>
                    <Button x:Name="BtnPresetPistols" Content="Pistols Only" Margin="0,0,8,8" MinWidth="120"/>
                    <Button x:Name="BtnPresetKnives" Content="Knives Only" Margin="0,0,8,8" MinWidth="120"/>
                  </WrapPanel>
                  <TextBlock Text="Each preset applies live right away and is saved, so it comes back after a server restart. Standard puts every weapon, the buy menu, and normal gravity back." Style="{StaticResource Muted}" TextWrapping="Wrap"/>
                </StackPanel>
              </Border>

              <Border Style="{StaticResource Card}">
                <StackPanel>
                  <TextBlock Text="Allow / Disallow Weapons" FontSize="16" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,4"/>
                  <TextBlock Text="Checked = allowed. Unchecked = nobody can buy or pick up that weapon." Style="{StaticResource Muted}" Margin="0,0,0,6"/>
                  <WrapPanel>
                    <CheckBox x:Name="ChkWpnAwp" Content="AWP" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnAuto" Content="Auto-Snipers" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnScout" Content="Scout" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnRifles" Content="Rifles" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnSmgs" Content="SMGs" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnShotguns" Content="Shotguns" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnHeavy" Content="Heavy / MGs" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnPistols" Content="Pistols" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                    <CheckBox x:Name="ChkWpnZeus" Content="Zeus" IsChecked="True" Margin="0,6,22,0" MinWidth="120"/>
                  </WrapPanel>
                  <WrapPanel Margin="0,14,0,0">
                    <Button x:Name="BtnApplyWeapons" Content="Apply Weapon Rules Live" Style="{StaticResource GoldBtn}" Margin="0,0,8,0" MinWidth="190"/>
                    <Button x:Name="BtnAllowAllWeapons" Content="Allow All" Margin="0,0,8,0" MinWidth="90"/>
                  </WrapPanel>
                  <TextBlock x:Name="TxtWeaponStatus" Text="" Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,8,0,0"/>
                </StackPanel>
              </Border>
            </StackPanel>
          </ScrollViewer>

          <!-- Right column -->
          <ScrollViewer Grid.Column="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <StackPanel Margin="0,0,6,0">
              <Border Style="{StaticResource Card}" Margin="0,0,0,12">
                <StackPanel>
                  <TextBlock Text="Deathmatch Grenades" FontSize="16" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,4"/>
                  <TextBlock Text="Checked grenades are given to every player when they spawn." Style="{StaticResource Muted}" Margin="0,0,0,6"/>
                  <WrapPanel>
                    <CheckBox x:Name="ChkNadeHE" Content="HE Grenade" Margin="0,6,22,0" MinWidth="150"/>
                    <CheckBox x:Name="ChkNadeFlash" Content="Flashbang" Margin="0,6,22,0" MinWidth="150"/>
                    <CheckBox x:Name="ChkNadeSmoke" Content="Smoke" Margin="0,6,22,0" MinWidth="150"/>
                    <CheckBox x:Name="ChkNadeMolly" Content="Molotov / Incendiary" Margin="0,6,22,0" MinWidth="170"/>
                  </WrapPanel>
                  <CheckBox x:Name="ChkNadeInfinite" Content="Infinite Ammo / Refill grenades"/>
                  <Button x:Name="BtnApplyGrenades" Content="Apply Grenades Live" Style="{StaticResource GoldBtn}" Margin="0,14,0,0" HorizontalAlignment="Left" MinWidth="170"/>
                  <TextBlock Text="Saved into server.cfg too, so grenades stay after a restart." Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,8,0,0"/>
                </StackPanel>
              </Border>

              <Border Style="{StaticResource Card}">
                <StackPanel>
                  <TextBlock Text="Gravity &amp; Player Speed" FontSize="16" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,4"/>
                  <TextBlock Text="Gravity and Player Speed now live on the Server &amp; Live Match tab, under Live Match &amp; Fun Controls." Style="{StaticResource Muted}" TextWrapping="Wrap"/>
                </StackPanel>
              </Border>
            </StackPanel>
          </ScrollViewer>
        </Grid>
      </TabItem>
      <TabItem Header="Setup &amp; Installer">
        <Grid Margin="0,10,0,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>

          <Border Grid.Row="0" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="14,12">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>
              <TextBlock Grid.Row="0" Text="Install folders" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,8"/>
              <Grid Grid.Row="1">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="10"/>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="10"/>
                  <ColumnDefinition Width="90"/>
                  <ColumnDefinition Width="10"/>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="8"/>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="8"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                  <TextBlock Text="SteamCMD folder (relative or full)" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtPathSteamCmd" Text=".\steamcmd"/>
                </StackPanel>
                <StackPanel Grid.Column="2">
                  <TextBlock Text="CS2 server folder (relative or full)" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtPathServer" Text=".\cs2-server"/>
                </StackPanel>
                <StackPanel Grid.Column="4">
                  <TextBlock Text="Game port" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtGamePort" Text="27015"/>
                </StackPanel>
                <Button x:Name="BtnBrowseServer" Grid.Column="6" Content="Browse" VerticalAlignment="Bottom" MinWidth="78" Height="32"/>
                <Button x:Name="BtnSavePaths" Grid.Column="8" Content="Save Paths" Style="{StaticResource GoldBtn}" VerticalAlignment="Bottom" MinWidth="96" Height="32"/>
                <Button x:Name="BtnUseDetected" Grid.Column="10" Content="Use Detected Install" VerticalAlignment="Bottom" MinWidth="150" Height="32"/>
              </Grid>
              <TextBlock x:Name="TxtInstallDetect" Grid.Row="2" Text="" Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,8,0,0"/>
            </Grid>
          </Border>

          <Border Grid.Row="1" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="14,12">
            <StackPanel>
              <TextBlock Text="Install, update, and repair" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,8"/>
              <WrapPanel>
                <Button x:Name="BtnInstallAll" Content="Install everything" Style="{StaticResource GreenBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnInstallServer" Content="Install / Update CS2 Server (SteamCMD)" Style="{StaticResource BlueBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnInstallMetamod" Content="Install / Update Metamod" Margin="0,0,8,6"/>
                <Button x:Name="BtnInstallCss" Content="Install / Update CounterStrikeSharp" Margin="0,0,8,6"/>
                <Button x:Name="BtnDeployPlugins" Content="Redeploy bundled plugins" Margin="0,0,8,6"/>
                <Button x:Name="BtnRepairMetamod" Content="Repair Metamod after CS2 update" Style="{StaticResource GoldBtn}" Margin="0,0,0,6"/>
              </WrapPanel>
              <TextBlock Text="SteamCMD is downloaded automatically. CS2 dedicated server app 730 is installed with anonymous login. Metamod:Source 2.x and CounterStrikeSharp (with runtime) are resolved from their latest releases. After every CS2 update the Metamod line is re-applied to gameinfo.gi." Style="{StaticResource Muted}" TextWrapping="Wrap"/>
            </StackPanel>
          </Border>

          <Border Grid.Row="2" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="14,12">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <StackPanel Grid.Column="0">
                <TextBlock Text="Game Server Login Token (GSLT)" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,0,6"/>
                <TextBox x:Name="TxtGslt" FontFamily="Consolas"/>
                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,6,0,0">
                  Required for public internet servers, not for LAN. Create a token at
                  <Hyperlink x:Name="LnkGslt" NavigateUri="https://steamcommunity.com/dev/managegameservers">https://steamcommunity.com/dev/managegameservers</Hyperlink>
                  and it is passed as +sv_setsteamaccount.
                </TextBlock>
              </StackPanel>
            </Grid>
          </Border>

          <Border Grid.Row="3" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="14,12">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <StackPanel Grid.Column="0">
                <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                  <TextBlock Text="Windows Firewall: Public / Private" FontSize="15" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,12,0"/>
                  <Border x:Name="BadgeNetworkMode" CornerRadius="4" Padding="8,2" Background="#374151" VerticalAlignment="Center">
                    <TextBlock x:Name="TxtNetworkModeBadge" Text="CHECKING" Foreground="#F9FAFB" FontWeight="SemiBold" FontSize="12"/>
                  </Border>
                </StackPanel>
                <TextBlock x:Name="TxtNetworkModeDetail" Text="" Style="{StaticResource Muted}" TextWrapping="Wrap"/>
                <Border x:Name="PanelPublicChecklist" Visibility="Collapsed" Margin="0,6,0,0" Background="#161A23" CornerRadius="6" Padding="8,6">
                  <TextBlock x:Name="TxtPublicChecklist" Text="" FontSize="12" TextWrapping="Wrap"/>
                </Border>
              </StackPanel>
              <StackPanel Grid.Column="1" Margin="14,0,0,0" VerticalAlignment="Center">
                <Button x:Name="BtnNetworkPrivate" Content="Set Private" Margin="0,0,0,6" MinWidth="120"/>
                <Button x:Name="BtnNetworkPublic" Content="Set Public" Style="{StaticResource GoldBtn}" Margin="0,0,0,6" MinWidth="120"/>
                <Button x:Name="BtnNetworkRefresh" Content="Refresh Status" MinWidth="120"/>
              </StackPanel>
            </Grid>
          </Border>

          <Border Grid.Row="4" Style="{StaticResource Card}" Padding="10,8">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,0,8">
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="Installer &amp; Setup Log" FontSize="12" FontWeight="SemiBold" Foreground="#DE9B35" Margin="0,0,12,0" VerticalAlignment="Center"/>
                  <TextBlock x:Name="TxtInstallerStatus" Text="Ready" Style="{StaticResource Muted}" VerticalAlignment="Center"/>
                </StackPanel>
                <Button x:Name="BtnClearInstallLog" Content="Clear Log" HorizontalAlignment="Right" Padding="10,4"/>
              </Grid>
              <TextBox x:Name="TxtInstallLog" Grid.Row="1"
                       IsReadOnly="True"
                       TextWrapping="Wrap"
                       VerticalScrollBarVisibility="Auto"
                       FontFamily="Consolas" FontSize="12"
                       Background="#0E1117"
                       BorderThickness="0"
                       AcceptsReturn="True"/>
            </Grid>
          </Border>
        </Grid>
      </TabItem>
    </TabControl>
  </Grid>
</Window>
'@

# ---------------------------------------------------------------------------
# Load XAML
# ---------------------------------------------------------------------------
$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$window = [Windows.Markup.XamlReader]::Load($reader)

$controlNames = @(
    'MainTabs',
    'TxtLocalConnect','BtnCopyLocal','TxtLanConnect','BtnCopyLan',
    'BadgeBorder','TxtStatus',
    'BtnStart','BtnStop','BtnRestart','BtnUpdate','BtnOpenFolder',
    'TxtHostname','CmbMode','CmbBots','CmbDifficulty',
    'ChkFfa','ChkArmor','ChkCheats','BtnSave',
    'BtnSwitchMap','BtnRestartMatch','BtnEndWarmup','BtnKickBots','BtnBotT','BtnBotCT','BtnApplyLive','BtnXray','BtnSlam',
    'TxtCommand','BtnSend','TxtLog',
    'LstMaps','TxtMapSearch','BtnCatAll','BtnCatOriginal','BtnCatWorkshop','BtnCatHl2dm','BtnCatVersus',
    'TxtWorkshopId','TxtWorkshopLabel','BtnLoadMap','BtnSaveWorkshop','BtnRemoveWorkshop','BtnScanWorkshop','TxtWorkshopCount',
    'ImgMapPreview','TxtMapPreviewMissing','TxtMapPreviewCaption','TxtMapPreviewSub',
    'BtnPresetStandard','BtnPresetDeagle','BtnPresetAwp','BtnPresetScout','BtnPresetPistols','BtnPresetKnives','TxtFunPreset',
    'ChkWpnAwp','ChkWpnAuto','ChkWpnScout','ChkWpnRifles','ChkWpnSmgs','ChkWpnShotguns','ChkWpnHeavy','ChkWpnPistols','ChkWpnZeus',
    'BtnApplyWeapons','BtnAllowAllWeapons','TxtWeaponStatus',
    'ChkNadeHE','ChkNadeFlash','ChkNadeSmoke','ChkNadeMolly','ChkNadeInfinite','BtnApplyGrenades',
    'SldGravity','TxtGravityValue','BtnGravMoon','BtnGravScout','BtnGravLow','BtnGravNormal','BtnApplyGravity',
    'SldSpeed','TxtSpeedValue','BtnSpeedSlow','BtnSpeedNormal','BtnSpeedFast','BtnSpeedTurbo','BtnSpeedMax','BtnApplySpeed',
    'TxtPathSteamCmd','TxtPathServer','TxtGamePort','BtnBrowseServer','BtnSavePaths','BtnUseDetected','TxtInstallDetect',
    'BtnInstallAll','BtnInstallServer','BtnInstallMetamod','BtnInstallCss','BtnDeployPlugins','BtnRepairMetamod',
    'TxtGslt','LnkGslt',
    'BadgeNetworkMode','TxtNetworkModeBadge','TxtNetworkModeDetail','PanelPublicChecklist','TxtPublicChecklist',
    'BtnNetworkPrivate','BtnNetworkPublic','BtnNetworkRefresh',
    'TxtInstallerStatus','BtnClearInstallLog','TxtInstallLog'
)

$ui = @{}
$missing = @()
foreach ($n in $controlNames) {
    $c = $window.FindName($n)
    if ($null -eq $c) { $missing += $n } else { $ui[$n] = $c }
}
if ($missing.Count -gt 0) {
    throw ('Missing named controls: ' + ($missing -join ', '))
}

if ($HeadlessTest) {
    if (-not ('SourceRconClient' -as [type])) { throw 'SourceRconClient failed to load.' }
    Write-Output ('HEADLESS_OK controls=' + $ui.Count)
    exit 0
}

$installerPath = Join-Path $script:ManagerDir 'CS2-Installer.ps1'
if (-not (Test-Path -LiteralPath $installerPath)) {
    throw ('Installer helpers were not found: ' + $installerPath)
}
. $installerPath

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Write-Log {
    param([string]$Message)
    $stamp = Get-Date -Format 'HH:mm:ss'
    $line = '[' + $stamp + '] ' + $Message
    if ($ui.TxtLog.Text.Length -gt 0) {
        $ui.TxtLog.AppendText([Environment]::NewLine + $line)
    } else {
        $ui.TxtLog.AppendText($line)
    }
    $ui.TxtLog.ScrollToEnd()
}

function Get-ComboText {
    param($Combo)
    if ($null -eq $Combo.SelectedItem) { return '' }
    return [string]$Combo.SelectedItem.Content
}

function Select-ComboText {
    param($Combo, [string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    foreach ($item in $Combo.Items) {
        if ([string]$item.Content -eq $Text) {
            $Combo.SelectedItem = $item
            return
        }
    }
}

function Get-Brush {
    param([string]$Hex)
    return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Hex)
}

function Get-LanIPv4 {
    try {
        $addrs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object {
            $_.IPAddress -ne '127.0.0.1' -and
            $_.IPAddress -notlike '169.254.*' -and
            $_.IPAddress -notlike '100.*' -and
            $_.InterfaceAlias -notlike 'vEthernet*' -and
            $_.InterfaceAlias -notlike '*Tailscale*' -and
            $_.InterfaceAlias -notlike '*Bluetooth*' -and
            $_.PrefixOrigin -ne 'WellKnown'
        })
        $lanAddrs = @($addrs | Where-Object {
            $_.AddressState -eq 'Preferred' -and (
                $_.IPAddress -like '10.*' -or $_.IPAddress -like '192.168.*' -or $_.IPAddress -match '^172\.(1[6-9]|2[0-9]|3[0-1])\.'
            )
        })
        $profiles = @{}
        try {
            Get-NetConnectionProfile -ErrorAction Stop | ForEach-Object { $profiles[[int]$_.InterfaceIndex] = [string]$_.NetworkCategory }
        } catch { }
        $routeCost = @{}
        try {
            Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | ForEach-Object {
                $cost = [int]$_.RouteMetric + [int]$_.InterfaceMetric
                $idx = [int]$_.InterfaceIndex
                if (-not $routeCost.ContainsKey($idx) -or $cost -lt $routeCost[$idx]) { $routeCost[$idx] = $cost }
            }
        } catch { }
        $ranked = foreach ($a in $lanAddrs) {
            $idx = [int]$a.InterfaceIndex
            $score = 5000
            if ($routeCost.ContainsKey($idx)) { $score = [int]$routeCost[$idx] }
            # Public adapters are not covered by the Private-only LAN firewall allow rules.
            if ($profiles.ContainsKey($idx) -and $profiles[$idx] -eq 'Public') { $score += 100000 }
            if ($a.InterfaceAlias -eq 'Ethernet') { $score -= 1 }
            [pscustomobject]@{ IPAddress = [string]$a.IPAddress; Score = $score }
        }
        $best = $ranked | Sort-Object Score | Select-Object -First 1
        if ($best) { return [string]$best.IPAddress }
    } catch { }
    return $script:FallbackIp
}

function Get-DedicatedServerProcesses {
    # ONLY the dedicated server. Never match the CS2 game client.
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='cs2.exe'" -ErrorAction SilentlyContinue)
    return @($procs | Where-Object { $_.CommandLine -and ($_.CommandLine -like '*-dedicated*') })
}

function New-RconPassword {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $sb = New-Object System.Text.StringBuilder
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 20
    $rng.GetBytes($bytes)
    foreach ($b in $bytes) {
        [void]$sb.Append($chars[$b % $chars.Length])
    }
    $rng.Dispose()
    return $sb.ToString()
}

function Get-SettingsObject {
    try {
        if ($ui.TxtPathSteamCmd) {
            $steam = ([string]$ui.TxtPathSteamCmd.Text).Trim()
            if ($steam) { $script:SteamCmdDirSetting = $steam }
        }
        if ($ui.TxtPathServer) {
            $server = ([string]$ui.TxtPathServer.Text).Trim()
            if ($server) { $script:ServerDirSetting = $server }
        }
        if ($ui.TxtGamePort -and [string]$ui.TxtGamePort.Text -match '^\d+$') {
            $p = [int]$ui.TxtGamePort.Text
            if ($p -ge 1 -and $p -le 65535) { $script:GamePort = $p; $script:RconPort = $p }
        }
        if ($ui.TxtGslt) { $script:Gslt = ([string]$ui.TxtGslt.Text).Trim() }
    } catch { }
    $hostname = [string]$ui.TxtHostname.Text
    $hostname = $hostname.Replace('"', '').Replace('\', '').Trim()
    if ([string]::IsNullOrWhiteSpace($hostname)) { $hostname = 'CS2 LAN Server' }

    $modeLabel = Get-ComboText $ui.CmbMode
    $selMap = $script:SelectedMap
    $mapLabel = ''
    if ($null -ne $selMap -and $selMap.kind -eq 'builtin') { $mapLabel = [string]$selMap.label }
    elseif ($script:LastBuiltInMapLabel) { $mapLabel = [string]$script:LastBuiltInMapLabel }
    $bots = Get-ComboText $ui.CmbBots
    $diffLabel = Get-ComboText $ui.CmbDifficulty
    $diff = 1
    if ($diffLabel -match '^(\d)') { $diff = [int]$Matches[1] }
    $botCount = 10
    if ($bots -match '^\d+$') { $botCount = [int]$bots }

    $pass = $script:RconPassword
    if ([string]::IsNullOrWhiteSpace($pass)) {
        $pass = New-RconPassword
        $script:RconPassword = $pass
    }

    $selKind = 'builtin'
    $selWsId = ''
    if ($null -ne $selMap -and $selMap.kind -eq 'workshop') { $selKind = 'workshop'; $selWsId = [string]$selMap.id }
    elseif ($null -eq $selMap -and $script:LastSelectedMapKind -eq 'workshop') { $selKind = 'workshop'; $selWsId = [string]$script:LastSelectedWorkshopId }
    return [pscustomobject]@{
        hostname        = $hostname
        modeLabel       = $modeLabel
        mode            = $script:ModeMap[$modeLabel]
        mapLabel        = $mapLabel
        map             = $script:MapMap[$mapLabel]
        botCount        = $botCount
        difficultyLabel = $diffLabel
        botDifficulty   = $diff
        freeForAll      = [bool]$ui.ChkFfa.IsChecked
        freeArmor       = [bool]$ui.ChkArmor.IsChecked
        cheats          = [bool]$ui.ChkCheats.IsChecked
        rconPassword    = $pass
        selectedMapKind = $selKind
        selectedWorkshopId = $selWsId
        steamCmdDir     = $script:SteamCmdDirSetting
        serverDir       = $script:ServerDirSetting
        gamePort        = [int]$script:GamePort
        gslt            = [string]$script:Gslt
        networkMode     = [string]$script:NetworkMode
    }
}

function Save-SettingsFiles {
    param([switch]$Quiet)
    $s = Get-SettingsObject
    if (-not $s.mode) { $s.mode = 'deathmatch' }
    if (-not $s.map) { $s.map = 'de_dust2' }

    $wsList = @()
    foreach ($e in $script:WorkshopMaps) {
        $wsList += [pscustomobject]@{ id = [string]$e.id; label = [string]$e.label }
    }
    $s | Add-Member -NotePropertyName workshopMaps -NotePropertyValue $wsList -Force
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $prev = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json
            foreach ($p in $prev.PSObject.Properties) {
                if (-not $s.PSObject.Properties[$p.Name]) {
                    $s | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
                }
            }
        } catch { }
    }
    if ($null -ne $script:Fun) {
        $s | Add-Member -NotePropertyName funModes -NotePropertyValue (Get-FunSettingsObject) -Force
    }
    $json = $s | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($script:SettingsPath, $json, (New-Object System.Text.UTF8Encoding $false))
    if (-not (Test-Path -LiteralPath $script:RootDir)) {
        New-Item -ItemType Directory -Path $script:RootDir -Force | Out-Null
    }

    $ffa = 0
    if ($s.freeForAll) { $ffa = 1 }
    $armor = 0
    if ($s.freeArmor) { $armor = 2 }
    $cheats = 0
    if ($s.cheats) { $cheats = 1 }
    $quotaMode = 'fill'
    if ($s.botCount -eq 0) { $quotaMode = 'normal' }

    $svLan = 1
    if ($script:NetworkMode -eq 'Public') { $svLan = 0 }
    $cfg = @(
        '// CS2 Server - written by CS2 Server Manager'
        ('hostname "' + $s.hostname + '"')
        ('sv_lan ' + $svLan)
        ('sv_cheats ' + $cheats)
        'mp_autoteambalance 0'
        'mp_autokick 0'
        'mp_limitteams 0'
        ('bot_quota ' + $s.botCount)
        ('bot_quota_mode ' + $quotaMode)
        ('bot_difficulty ' + $s.botDifficulty)
        ('mp_teammates_are_enemies ' + $ffa)
        ('mp_free_armor ' + $armor)
        ('rcon_password "' + $s.rconPassword + '"')
        ''
    )
    if ($null -ne $script:Fun) {
        $cfg = @($cfg) + @(Get-FunCfgLines) + @('')
    }
    $cfg = $cfg -join [Environment]::NewLine

    [System.IO.File]::WriteAllText($script:CfgRoot, $cfg, (New-Object System.Text.UTF8Encoding $false))

    $copied = $false
    if (Test-Path -LiteralPath $script:CfgGameDir) {
        Copy-Item -LiteralPath $script:CfgRoot -Destination $script:CfgGame -Force
        $copied = $true
    }

    if (-not $Quiet) {
        if ($copied) {
            Write-Log 'Settings saved. server.cfg written and copied to game\csgo\cfg.'
        } else {
            Write-Log 'Settings saved. server.cfg written. game\csgo\cfg is not present yet, so it was not copied there.'
        }
    }
    return $s
}

function Import-Settings {
    if (-not (Test-Path -LiteralPath $script:SettingsPath)) {
        $legacy = Join-Path $script:RootDir 'manager-settings.json'
        if ($legacy -ne $script:SettingsPath -and (Test-Path -LiteralPath $legacy)) {
            try { Copy-Item -LiteralPath $legacy -Destination $script:SettingsPath -Force } catch { }
        }
    }
    if (-not (Test-Path -LiteralPath $script:SettingsPath)) {
        $script:RconPassword = New-RconPassword
        Import-InstallerSettings $null
        return
    }
    try {
        $raw = [System.IO.File]::ReadAllText($script:SettingsPath)
        $s = $raw | ConvertFrom-Json
        Import-InstallerSettings $s
        if ($s.hostname) { $ui.TxtHostname.Text = [string]$s.hostname }
        if ($s.modeLabel) { Select-ComboText $ui.CmbMode ([string]$s.modeLabel) }
        if ($s.mapLabel) { $script:LastBuiltInMapLabel = [string]$s.mapLabel }
        if ($s.PSObject.Properties['selectedMapKind'] -and [string]$s.selectedMapKind -eq 'workshop' -and $s.PSObject.Properties['selectedWorkshopId'] -and [string]$s.selectedWorkshopId) {
            $script:LastSelectedMapKind = 'workshop'
            $script:LastSelectedWorkshopId = [string]$s.selectedWorkshopId
            $script:PendingSavedSelection = 'w:' + [string]$s.selectedWorkshopId
        } elseif ($s.map) {
            $script:PendingSavedSelection = 'b:' + [string]$s.map
        } elseif ($s.mapLabel -and $script:MapMap.ContainsKey([string]$s.mapLabel)) {
            $script:PendingSavedSelection = 'b:' + [string]$script:MapMap[[string]$s.mapLabel]
        }
        if ($null -ne $s.botCount) { Select-ComboText $ui.CmbBots ([string]$s.botCount) }
        if ($s.difficultyLabel) { Select-ComboText $ui.CmbDifficulty ([string]$s.difficultyLabel) }
        if ($null -ne $s.freeForAll) { $ui.ChkFfa.IsChecked = [bool]$s.freeForAll }
        if ($null -ne $s.freeArmor) { $ui.ChkArmor.IsChecked = [bool]$s.freeArmor }
        if ($null -ne $s.cheats) { $ui.ChkCheats.IsChecked = [bool]$s.cheats }
        if ($s.rconPassword) {
            $script:RconPassword = [string]$s.rconPassword
        } else {
            $script:RconPassword = New-RconPassword
        }
    } catch {
        $script:RconPassword = New-RconPassword
        Import-InstallerSettings $null
        Write-Log ('Could not read saved settings: ' + $_.Exception.Message)
    }
}

function Update-StatusBadge {
    $procs = @(Get-DedicatedServerProcesses)
    if ($procs.Count -gt 0) {
        $pidText = ($procs | ForEach-Object { $_.ProcessId }) -join ', '
        $ui.TxtStatus.Text = 'RUNNING (PID ' + $pidText + ')'
        $ui.TxtStatus.Foreground = Get-Brush '#22C55E'
        $ui.BadgeBorder.Background = Get-Brush '#14301F'
        $ui.BadgeBorder.BorderBrush = Get-Brush '#22C55E'
        $script:ServerRunning = $true
    } else {
        $ui.TxtStatus.Text = 'STOPPED'
        $ui.TxtStatus.Foreground = Get-Brush '#9CA3AF'
        $ui.BadgeBorder.Background = Get-Brush '#2A3142'
        $ui.BadgeBorder.BorderBrush = Get-Brush '#3A4358'
        $script:ServerRunning = $false
    }
}

function Test-SteamCmdBusy {
    $steam = @(Get-CimInstance Win32_Process -Filter "Name='steamcmd.exe'" -ErrorAction SilentlyContinue)
    return ($steam.Count -gt 0)
}

function Start-DedicatedServer {
    if (-not (Test-Path -LiteralPath $script:ExePath)) {
        [System.Windows.MessageBox]::Show(
            "The CS2 dedicated server program was not found yet:`n$($script:ExePath)`n`nOpen Setup & Installer and click Install, or wait until SteamCMD finishes.",
            'CS2 Server Manager',
            'OK',
            'Information') | Out-Null
        Write-Log 'Start cancelled: cs2.exe is not present yet.'
        return
    }

    if (Test-SteamCmdBusy) {
        $answer = [System.Windows.MessageBox]::Show(
            "SteamCMD is still running (download or validation).`n`nStarting the server now can fail if files are still being verified. Start anyway?",
            'CS2 Server Manager',
            'YesNo',
            'Warning')
        if ($answer -ne 'Yes') {
            Write-Log 'Start cancelled while SteamCMD is still running.'
            return
        }
    }

    $existing = @(Get-DedicatedServerProcesses)
    if ($existing.Count -gt 0) {
        Write-Log ('Dedicated server is already running (PID ' + $existing[0].ProcessId + ').')
        return
    }

    $s = Save-SettingsFiles -Quiet
    if (-not (Test-Path -LiteralPath $script:CfgGameDir)) {
        [System.Windows.MessageBox]::Show(
            "The server config folder is not ready yet:`n$($script:CfgGameDir)`n`nSteamCMD may still be finishing. Wait until the download completes, then try again.",
            'CS2 Server Manager',
            'OK',
            'Information') | Out-Null
        Write-Log 'Start cancelled: game\csgo\cfg is not present yet.'
        return
    }
    Copy-Item -LiteralPath $script:CfgRoot -Destination $script:CfgGame -Force

    $mode = $s.mode
    $map = $s.map
    $pass = $s.rconPassword

    $bindIp = Get-LanIPv4
    $mapArgs = Get-StartMapArguments $script:SelectedMap
    $port = [int]$script:GamePort
    if ($port -le 0) { $port = 27015 }
    $svLan = 1
    if ($script:NetworkMode -eq 'Public') { $svLan = 0 }
    $argList = '-dedicated -console -usercon -condebug -ip ' + $bindIp + ' -port ' + $port + ' +sv_lan ' + $svLan + ' +game_alias ' + $mode + ' ' + $mapArgs + ' +exec server.cfg +rcon_password ' + $pass
    $gslt = ([string]$script:Gslt).Trim()
    if ($gslt) { $argList += ' +sv_setsteamaccount ' + $gslt }
    if ($script:NetworkMode -eq 'Public' -and -not $gslt) {
        Write-Log 'Public mode is on, but no GSLT is set. Internet players may be unable to join until you add a Game Server Login Token in Setup & Installer.'
    }
    $startedOn = $map
    if ($null -ne $script:SelectedMap) {
        if ($script:SelectedMap.kind -eq 'workshop') { $startedOn = 'Workshop map ' + [string]$script:SelectedMap.label + ' (' + [string]$script:SelectedMap.id + ')' }
        else { $startedOn = [string]$script:SelectedMap.mapName }
    }

    Start-Process -FilePath $script:ExePath -WorkingDirectory $script:RootDir -ArgumentList $argList -WindowStyle Minimized | Out-Null
    Write-Log ('Started dedicated server: ' + $mode + ' on ' + $startedOn + '. The server console window is minimized; open it from the taskbar to inspect.')
    Start-Sleep -Milliseconds 800
    Update-StatusBadge
}

function Stop-DedicatedServer {
    $procs = @(Get-DedicatedServerProcesses)
    if ($procs.Count -eq 0) {
        Write-Log 'Stop: no dedicated server process is running. Your CS2 game client was not touched.'
        return
    }
    foreach ($p in $procs) {
        # Re-check the command line immediately before stopping.
        $fresh = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $p.ProcessId) -ErrorAction SilentlyContinue
        if (-not $fresh) { continue }
        if ($fresh.Name -ne 'cs2.exe') { continue }
        if (-not ($fresh.CommandLine -like '*-dedicated*')) {
            Write-Log ('Skipped PID ' + $p.ProcessId + ' because it is not the dedicated server.')
            continue
        }
        try {
            $gp = Get-Process -Id $p.ProcessId -ErrorAction Stop
            $closed = $false
            try { $closed = $gp.CloseMainWindow() } catch { $closed = $false }
            if ($closed) {
                if (-not $gp.WaitForExit(4000)) {
                    Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
                }
            } else {
                Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
            }
            Write-Log ('Stopped dedicated server PID ' + $p.ProcessId + '.')
        } catch {
            Write-Log ('Could not stop PID ' + $p.ProcessId + ': ' + $_.Exception.Message)
        }
    }
    Start-Sleep -Milliseconds 400
    Update-StatusBadge
}

function Get-RconCandidateHosts {
    $candidates = New-Object System.Collections.Generic.List[string]
    $pids = @(Get-DedicatedServerProcesses | ForEach-Object { $_.ProcessId })
    try {
        $listeners = @(Get-NetTCPConnection -LocalPort $script:RconPort -State Listen -ErrorAction Stop | Where-Object { $pids -contains $_.OwningProcess })
        foreach ($l in $listeners) {
            $addr = [string]$l.LocalAddress
            if ($addr -eq '0.0.0.0' -or $addr -eq '::' -or $addr -eq '::0') {
                if (-not $candidates.Contains('127.0.0.1')) { [void]$candidates.Add('127.0.0.1') }
            } elseif ($addr -and -not $candidates.Contains($addr)) {
                [void]$candidates.Add($addr)
            }
        }
    } catch { }
    foreach ($h in @('127.0.0.1', $script:LanIp, 'localhost')) {
        if ($h -and -not $candidates.Contains([string]$h)) { [void]$candidates.Add([string]$h) }
    }
    return @($candidates)
}


# ---------------------------------------------------------------------------
# Workshop maps
# ---------------------------------------------------------------------------
$script:WorkshopRoots = @(
    'C:\Program Files (x86)\Steam\steamapps\workshop\content\730',
    (Join-Path $script:RootDir 'steamapps\workshop\content\730')
)
$script:WorkshopMaps = New-Object System.Collections.Generic.List[object]

function Get-WorkshopIdFromText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $t = $Text.Trim()
    if ($t -match '^\d{5,20}$') { return $t }
    if ($t -match '[?&]id=(\d{5,20})') { return $Matches[1] }
    if ($t -match 'sharedfiles/filedetails/(\d{5,20})') { return $Matches[1] }
    if ($t -match '(\d{6,20})') { return $Matches[1] }
    return ''
}

function Get-WorkshopTitleFromFolder {
    param([string]$Folder)
    $pf = Join-Path $Folder 'publish_data.txt'
    if (Test-Path -LiteralPath $pf) {
        try {
            $raw = [System.IO.File]::ReadAllText($pf)
            if ($raw -match '"title"\s+"([^"]*)"') {
                $title = $Matches[1].Trim()
                if ($title) { return $title }
            }
            if ($raw -match '"source_folder"\s+"([^"]*)"') {
                $src = $Matches[1].Trim()
                if ($src) { return $src }
            }
        } catch { }
    }
    return ''
}

function Find-LocalWorkshopMaps {
    $found = [ordered]@{}
    foreach ($root in $script:WorkshopRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)
        foreach ($d in $dirs) {
            if ($d.Name -notmatch '^\d{5,20}$') { continue }
            # CS2 workshop maps ship as .vpk files. Old CS:GO items are *_legacy.bin and are skipped.
            $vpk = @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.vpk' -File -Recurse -ErrorAction SilentlyContinue)
            if ($vpk.Count -eq 0) { continue }
            if (-not $found.Contains($d.Name)) {
                $title = Get-WorkshopTitleFromFolder $d.FullName
                if (-not $title) { $title = 'Workshop ' + $d.Name }
                $found[$d.Name] = $title
            }
        }
    }
    return $found
}

function Get-WorkshopDisplay {
    param($Entry)
    $label = [string]$Entry.label
    if ([string]::IsNullOrWhiteSpace($label)) { $label = 'Workshop' }
    return ($label + ' (' + $Entry.id + ')')
}

function Find-WorkshopEntry {
    param([string]$Id)
    foreach ($e in $script:WorkshopMaps) {
        if ([string]$e.id -eq $Id) { return $e }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Unified Maps section (built-in CS2 + Workshop maps, category tabs, one preview)
# ---------------------------------------------------------------------------
$script:MapCategories = @(
    @{ key = 'all';      name = 'All';            button = 'BtnCatAll' },
    @{ key = 'original'; name = 'Original CS2';   button = 'BtnCatOriginal' },
    @{ key = 'workshop'; name = 'Workshop CS2';   button = 'BtnCatWorkshop' },
    @{ key = 'hl2dm';    name = 'Workshop HL2DM'; button = 'BtnCatHl2dm' },
    @{ key = 'versus';   name = 'Versus';         button = 'BtnCatVersus' }
)
$script:MapCategory = 'all'
$script:SelectedMap = $null
$script:MapListUpdating = $false
$script:MapPreviewHoverKey = ''
$script:PendingSavedSelection = $null

function Get-WorkshopCategory {
    param([string]$Label, [string]$Id)
    $l = ([string]$Label).ToLowerInvariant()
    if ($l -match 'hl2dm|half-life|half life|\bhl2\b|\bhl1\b') { return 'hl2dm' }
    if ($l -match '1\s*v\s*s?\s*\d|2\s*v\s*s?\s*2|\baim\b|versus|multi\s*arena|\bam_|duel|arena') { return 'versus' }
    return 'workshop'
}

function Get-AllMapRecords {
    $records = New-Object System.Collections.Generic.List[object]
    foreach ($label in @('Dust II (de_dust2)','Mirage (de_mirage)','Inferno (de_inferno)','Nuke (de_nuke)','Ancient (de_ancient)','Anubis (de_anubis)','Vertigo (de_vertigo)','Overpass (de_overpass)','Office (cs_office)','Italy (cs_italy)')) {
        $name = [string]$script:MapMap[$label]
        [void]$records.Add([pscustomobject]@{
            key = 'b:' + $name; kind = 'builtin'; id = $name; mapName = $name; label = $label
            category = 'original'; display = '[Built-in] ' + $label; title = $label; badge = 'Original CS2'
        })
    }
    $ws = @($script:WorkshopMaps | Sort-Object { ([string]$_.label).ToLowerInvariant() })
    foreach ($e in $ws) {
        $cat = Get-WorkshopCategory ([string]$e.label) ([string]$e.id)
        $tag = 'Workshop'
        if ($cat -eq 'hl2dm') { $tag = 'HL2DM' } elseif ($cat -eq 'versus') { $tag = 'Versus' }
        [void]$records.Add([pscustomobject]@{
            key = 'w:' + [string]$e.id; kind = 'workshop'; id = [string]$e.id; mapName = ''; label = [string]$e.label
            category = $cat; display = '[' + $tag + '] ' + (Get-WorkshopDisplay $e); title = (Get-WorkshopDisplay $e); badge = $(if ($cat -eq 'hl2dm') { 'Workshop HL2DM' } elseif ($cat -eq 'versus') { 'Versus' } else { 'Workshop CS2' })
        })
    }
    return $records
}

function Find-MapRecord {
    param([string]$Key)
    if ([string]::IsNullOrWhiteSpace($Key)) { return $null }
    foreach ($r in (Get-AllMapRecords)) { if ($r.key -eq $Key) { return $r } }
    return $null
}

function Update-MapCategoryTabs {
    $all = @(Get-AllMapRecords)
    foreach ($c in $script:MapCategories) {
        $btn = $ui[$c.button]
        if ($null -eq $btn) { continue }
        $count = $all.Count
        if ($c.key -ne 'all') { $count = @($all | Where-Object { $_.category -eq $c.key }).Count }
        $btn.Content = $c.name + ' (' + $count + ')'
        if ($c.key -eq $script:MapCategory) {
            $btn.Background = Get-Brush '#DE9B35'
            $btn.BorderBrush = Get-Brush '#DE9B35'
            $btn.Foreground = Get-Brush '#1A1206'
        } else {
            $btn.ClearValue([System.Windows.Controls.Control]::BackgroundProperty)
            $btn.ClearValue([System.Windows.Controls.Control]::BorderBrushProperty)
            $btn.ClearValue([System.Windows.Controls.Control]::ForegroundProperty)
        }
    }
}

function Update-WorkshopDropdown {
    # Rebuilds the unified Maps list (name kept so existing Workshop save/remove/scan code keeps working).
    param([string]$SelectId)
    if ($SelectId) {
        $rec = Find-MapRecord ('w:' + $SelectId)
        if ($rec) { $script:SelectedMap = $rec }
    }
    if ($null -eq $script:SelectedMap -and $null -ne $script:PendingSavedSelection) {
        $script:SelectedMap = Find-MapRecord ([string]$script:PendingSavedSelection)
        $script:PendingSavedSelection = $null
    }
    if ($null -ne $script:SelectedMap) {
        $fresh = Find-MapRecord ([string]$script:SelectedMap.key)
        if ($fresh) { $script:SelectedMap = $fresh } else { $script:SelectedMap = $null }
    }
    if ($null -eq $script:SelectedMap) { $script:SelectedMap = Find-MapRecord 'b:de_dust2' }

    $all = @(Get-AllMapRecords)
    $search = ''
    if ($ui.TxtMapSearch) { $search = ([string]$ui.TxtMapSearch.Text).Trim().ToLowerInvariant() }
    $script:MapListUpdating = $true
    try {
        $ui.LstMaps.Items.Clear()
        $selectItem = $null
        foreach ($r in $all) {
            if ($script:MapCategory -ne 'all' -and $r.category -ne $script:MapCategory) { continue }
            if ($search) {
                $hay = ($r.display + ' ' + $r.id + ' ' + $r.label).ToLowerInvariant()
                if (-not $hay.Contains($search)) { continue }
            }
            $item = New-Object System.Windows.Controls.ListBoxItem
            $item.Content = $r
            $item.Tag = $r
            if ($script:MapThumbTemplate) { $item.ContentTemplate = $script:MapThumbTemplate }
            if ($r.kind -eq 'builtin') {
                $item.ToolTip = Get-PreviewBitmap (Get-BuiltInPreviewPath ([string]$r.mapName))
            } else {
                $item.ToolTip = Get-PreviewBitmap (Get-WorkshopPreviewPath ([string]$r.id))
            }
            [System.Windows.Controls.ToolTipService]::SetIsEnabled($item, $false)
            Register-MapPreviewHover $item 'map'
            [void]$ui.LstMaps.Items.Add($item)
            if ($script:SelectedMap -and $r.key -eq $script:SelectedMap.key) { $selectItem = $item }
        }
        if ($selectItem) {
            $ui.LstMaps.SelectedItem = $selectItem
            try { $ui.LstMaps.ScrollIntoView($selectItem) } catch { }
        }
    } finally {
        $script:MapListUpdating = $false
    }
    $shown = $ui.LstMaps.Items.Count
    $ui.TxtWorkshopCount.Text = [string]$shown + ' of ' + $all.Count + ' maps'
    Update-MapCategoryTabs
    Show-MapPreview
}

function Set-MapCategory {
    param([string]$Key)
    $script:MapCategory = $Key
    Update-WorkshopDropdown
}

function Select-MapRecord {
    param($Record)
    if ($null -eq $Record) { return }
    $script:SelectedMap = $Record
    if ($Record.kind -eq 'builtin') { $script:LastBuiltInMapLabel = [string]$Record.label }
    if ($Record.kind -eq 'workshop') {
        $ui.TxtWorkshopId.Text = [string]$Record.id
        $ui.TxtWorkshopLabel.Text = [string]$Record.label
    }
    Show-MapPreview
}

function Show-MapPreview {
    param($Record, [switch]$Hover)
    try {
        if ($null -eq $Record) { $Record = $script:SelectedMap }
        if ($null -eq $Record) {
            $ui.ImgMapPreview.Source = $null
            $ui.TxtMapPreviewCaption.Text = 'Map preview'
            $ui.TxtMapPreviewSub.Text = ''
            $ui.TxtMapPreviewMissing.Text = 'Pick a map to see its preview'
            return
        }
        $bmp = $null
        if ($Record.kind -eq 'builtin') {
            $bmp = Get-PreviewBitmap (Get-BuiltInPreviewPath ([string]$Record.mapName))
            $ui.TxtMapPreviewCaption.Text = [string]$Record.label
            $sub = 'Built-in CS2 map (' + [string]$Record.mapName + ')'
            if (-not $bmp) { $ui.TxtMapPreviewMissing.Text = 'No preview cached for this map' }
        } else {
            $id = [string]$Record.id
            $bmp = Get-PreviewBitmap (Get-WorkshopPreviewPath $id)
            $name = [string]$Record.label
            if ([string]::IsNullOrWhiteSpace($name)) { $name = 'Workshop map' }
            $ui.TxtMapPreviewCaption.Text = $name
            $sub = 'Workshop ID ' + $id
            if ($Record.category -eq 'hl2dm') { $sub = 'Workshop HL2DM  |  ' + $sub }
            elseif ($Record.category -eq 'versus') { $sub = 'Versus  |  ' + $sub }
            if (-not $bmp) {
                if ($script:PreviewJobs.ContainsKey($id)) {
                    $ui.TxtMapPreviewMissing.Text = 'Loading preview from Steam...'
                } else {
                    $ui.TxtMapPreviewMissing.Text = 'Preview not available yet'
                    Start-WorkshopPreviewFetch $id
                    if ($script:PreviewJobs.ContainsKey($id)) { $ui.TxtMapPreviewMissing.Text = 'Loading preview from Steam...' }
                }
            }
        }
        $ui.ImgMapPreview.Source = $bmp
        if ($bmp) { $ui.TxtMapPreviewMissing.Text = '' }
        if ($Hover) { $sub = $sub + '  |  hovering' }
        elseif ($null -eq $ui.LstMaps.SelectedItem) { $sub = $sub + '  |  selected (hidden by filter)' }
        $ui.TxtMapPreviewSub.Text = $sub
    } catch { }
}

function Get-SelectedModeKey {
    $label = Get-ComboText $ui.CmbMode
    if ($label -and $script:ModeMap.ContainsKey($label)) { return [string]$script:ModeMap[$label] }
    return 'casual'
}

function Get-GameModeSyncCommands {
    # game_type / game_mode pairs CS2 uses for each mode.
    param([string]$Mode)
    switch ($Mode) {
        'deathmatch'  { return @('game_type 1', 'game_mode 2') }
        'casual'      { return @('game_type 0', 'game_mode 0') }
        'competitive' { return @('game_type 0', 'game_mode 1') }
        'wingman'     { return @('game_type 0', 'game_mode 2') }
        'armsrace'    { return @('game_type 1', 'game_mode 0') }
        default       { return @() }
    }
}

function Get-LoadMapCommands {
    # Commands Load Map sends: selected Game Mode first, then the map change.
    param($Record, [string]$Mode)
    if ($null -eq $Record) { return @() }
    $cmds = @(Get-GameModeSyncCommands $Mode)
    if ($Record.kind -eq 'workshop') { $cmds += ('host_workshop_map ' + [string]$Record.id) }
    else { $cmds += ('changelevel ' + [string]$Record.mapName) }
    return $cmds
}

function Get-StartMapArguments {
    param($Record)
    if ($null -ne $Record -and $Record.kind -eq 'workshop') { return ('+host_workshop_map ' + [string]$Record.id) }
    $map = 'de_dust2'
    if ($null -ne $Record -and $Record.mapName) { $map = [string]$Record.mapName }
    return ('+map ' + $map)
}

function Invoke-LoadSelectedMap {
    $rec = $script:SelectedMap
    if ($null -eq $rec) { Write-Log 'Load Map: pick a map from the Maps list first.'; return }
    if (@(Get-DedicatedServerProcesses).Count -eq 0) {
        Write-Log 'The server is stopped. Click Start Server first, then click Load Map.'
        return
    }
    $mode = Get-SelectedModeKey
    $cmds = @(Get-LoadMapCommands -Record $rec -Mode $mode)
    $modeLabel = Get-ComboText $ui.CmbMode
    if ($rec.kind -eq 'workshop') {
        Write-Log ('Loading Workshop map ' + [string]$rec.label + ' (' + [string]$rec.id + ') in ' + $modeLabel + '. The first time, CS2 may take a few seconds to download it from the Steam Workshop.')
    } else {
        Write-Log ('Loading ' + [string]$rec.label + ' in ' + $modeLabel + '.')
    }
    [void](Invoke-RconBatch -Commands $cmds -Label 'Load Map')
    try { [void](Save-SettingsFiles -Quiet) } catch { }
}

function Save-WorkshopList {
    # Rewrite manager-settings.json, keeping the match settings and RCON password.
    $s = Get-SettingsObject
    if (-not $s.mode) { $s.mode = 'deathmatch' }
    if (-not $s.map) { $s.map = 'de_dust2' }
    $list = @()
    foreach ($e in $script:WorkshopMaps) {
        $list += [pscustomobject]@{ id = [string]$e.id; label = [string]$e.label }
    }
    $s | Add-Member -NotePropertyName workshopMaps -NotePropertyValue $list -Force
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $prev = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json
            foreach ($p in $prev.PSObject.Properties) {
                if (-not $s.PSObject.Properties[$p.Name]) {
                    $s | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
                }
            }
        } catch { }
    }
    $json = $s | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($script:SettingsPath, $json, (New-Object System.Text.UTF8Encoding $false))
}

function Import-WorkshopList {
    $script:WorkshopMaps.Clear()
    $hadSavedList = $false
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $saved = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json
            if ($saved.PSObject.Properties['workshopMaps'] -and $null -ne $saved.workshopMaps) {
                $hadSavedList = $true
                foreach ($e in @($saved.workshopMaps)) {
                    $id = [string]$e.id
                    if ($id -match '^\d{5,20}$' -and -not (Find-WorkshopEntry $id)) {
                        [void]$script:WorkshopMaps.Add([pscustomobject]@{ id = $id; label = [string]$e.label })
                    }
                }
            }
        } catch { }
    }
    if (-not $hadSavedList) {
        $local = Find-LocalWorkshopMaps
        foreach ($id in $local.Keys) {
            [void]$script:WorkshopMaps.Add([pscustomobject]@{ id = [string]$id; label = [string]$local[$id] })
        }
        if ($script:WorkshopMaps.Count -gt 0) { Save-WorkshopList }
    }
    Update-WorkshopDropdown
}

function Get-SelectedWorkshopId {
    $typed = Get-WorkshopIdFromText ([string]$ui.TxtWorkshopId.Text)
    if ($typed) { return $typed }
    if ($ui.CmbWorkshop.SelectedItem -and $ui.CmbWorkshop.SelectedItem.Tag) {
        return [string]$ui.CmbWorkshop.SelectedItem.Tag
    }
    return ''
}

function Save-WorkshopMapEntry {
    $raw = [string]$ui.TxtWorkshopId.Text
    $id = Get-WorkshopIdFromText $raw
    if (-not $id -and [string]::IsNullOrWhiteSpace($raw) -and $null -ne $script:SelectedMap -and $script:SelectedMap.kind -eq 'workshop') {
        $id = [string]$script:SelectedMap.id
    }
    if (-not $id) {
        Write-Log 'Save Map: paste a Workshop URL or numeric ID first.'
        return
    }
    $label = ([string]$ui.TxtWorkshopLabel.Text).Trim()
    $existing = Find-WorkshopEntry $id
    if ($existing) {
        if ($label) { $existing.label = $label }
        Write-Log ('Updated Workshop map ' + (Get-WorkshopDisplay $existing) + '.')
    } else {
        if (-not $label) { $label = 'Workshop ' + $id }
        [void]$script:WorkshopMaps.Add([pscustomobject]@{ id = $id; label = $label })
        Write-Log ('Saved Workshop map ' + $label + ' (' + $id + ').')
    }
    Save-WorkshopList
    Update-WorkshopDropdown -SelectId $id
}

function Remove-WorkshopMapEntry {
    $id = ''
    if ($null -ne $script:SelectedMap -and $script:SelectedMap.kind -eq 'workshop') {
        $id = [string]$script:SelectedMap.id
    }
    $typed = Get-WorkshopIdFromText ([string]$ui.TxtWorkshopId.Text)
    if (-not $id -and $typed -and (Find-WorkshopEntry $typed)) { $id = $typed }
    $entry = $null
    if ($id) { $entry = Find-WorkshopEntry $id }
    if (-not $entry) {
        Write-Log 'Remove: pick a Workshop map from the list first.'
        return
    }
    [void]$script:WorkshopMaps.Remove($entry)
    if ($null -ne $script:SelectedMap -and $script:SelectedMap.key -eq ('w:' + [string]$entry.id)) { $script:SelectedMap = $null }
    Save-WorkshopList
    Update-WorkshopDropdown
    Write-Log ('Removed Workshop map ' + (Get-WorkshopDisplay $entry) + ' from your list.')
}

function Sync-LocalWorkshopMaps {
    $local = Find-LocalWorkshopMaps
    $added = 0
    foreach ($id in $local.Keys) {
        if (-not (Find-WorkshopEntry ([string]$id))) {
            [void]$script:WorkshopMaps.Add([pscustomobject]@{ id = [string]$id; label = [string]$local[$id] })
            $added++
        }
    }
    if ($added -gt 0) { Save-WorkshopList }
    Update-WorkshopDropdown
    Write-Log ('Scan Steam: found ' + $local.Count + ' CS2 Workshop maps on this PC, added ' + $added + ' new to your list.')
}

function Invoke-LoadWorkshopMap {
    $raw = [string]$ui.TxtWorkshopId.Text
    $id = Get-WorkshopIdFromText $raw
    if (-not $id -and -not [string]::IsNullOrWhiteSpace($raw)) {
        Write-Log 'Load Workshop Map: could not find a numeric Workshop ID in that text.'
        return
    }
    if (-not $id) { $id = Get-SelectedWorkshopId }
    if (-not $id) {
        Write-Log 'Load Workshop Map: pick a map from the list or paste a Workshop URL or ID.'
        return
    }
    if (@(Get-DedicatedServerProcesses).Count -eq 0) {
        Write-Log ('The server is stopped. Click Start Server first, then click Load Workshop Map to switch to Workshop map ' + $id + '.')
        return
    }
    Write-Log ('Loading Workshop map ' + $id + '. The first time, CS2 may take a few seconds to download it from the Steam Workshop.')
    Invoke-Rcon ('host_workshop_map ' + $id)
}

function Invoke-RconResult {
    param([string]$Command)
    $fail = [pscustomobject]@{ Ok = $false; Reply = '' }
    $procs = @(Get-DedicatedServerProcesses)
    if ($procs.Count -eq 0) {
        Write-Log 'Server is not running, so the live command was not sent.'
        return $fail
    }
    if ([string]::IsNullOrWhiteSpace($script:RconPassword)) {
        Write-Log 'No RCON password is saved yet. Click Save Settings, then restart the server so it loads the password.'
        return $fail
    }
    $client = $null
    $connectedHost = $null
    $lastError = ''
    foreach ($candidate in (Get-RconCandidateHosts)) {
        $tryClient = New-Object SourceRconClient
        try {
            $tryClient.Connect($candidate, $script:RconPort, 1500)
            $client = $tryClient
            $connectedHost = $candidate
            break
        } catch {
            $lastError = $_.Exception.Message
            $tryClient.Dispose()
        }
    }
    if ($null -eq $client) {
        Write-Log ('RCON error: could not reach the server console on port ' + $script:RconPort + '. ' + $lastError)
        return $fail
    }
    try {
        $ok = $client.Authenticate($script:RconPassword)
        if (-not $ok) {
            Write-Log 'RCON login failed. If the server was started before this password was saved, restart it from this manager so it picks up the password.'
            return $fail
        }
        $reply = $client.Execute($Command)
        Write-Log ('> ' + $Command)
        if ($reply -and $reply.Trim().Length -gt 0) {
            foreach ($line in ($reply -split "`r`n|`n|`r")) {
                if ($line -and $line.Trim().Length -gt 0) {
                    Write-Log ('  ' + $line.TrimEnd())
                }
            }
        } else {
            Write-Log '  (command sent)'
        }
        return [pscustomobject]@{ Ok = $true; Reply = [string]$reply }
    } catch {
        Write-Log ('RCON error: ' + $_.Exception.Message)
        return $fail
    } finally {
        $client.Dispose()
    }
}

function Invoke-Rcon {
    param([string]$Command)
    [void](Invoke-RconResult -Command $Command)
}

function Set-XrayButtonState {
    param([bool]$On)
    $script:XrayOn = $On
    if ($On) {
        $ui.BtnXray.Content = 'X-Ray: ON'
        $ui.BtnXray.Background = Get-Brush '#A855F7'
        $ui.BtnXray.BorderBrush = Get-Brush '#F59E0B'
        $ui.BtnXray.Foreground = Get-Brush '#FFFFFF'
    } else {
        $ui.BtnXray.Content = 'X-Ray: OFF'
        $ui.BtnXray.Background = Get-Brush '#252C3A'
        $ui.BtnXray.BorderBrush = Get-Brush '#2A3142'
        $ui.BtnXray.Foreground = Get-Brush '#E5E7EB'
    }
}

function Set-SlamButtonState {
    param([bool]$On)
    $script:SlamOn = $On
    if ($On) {
        $ui.BtnSlam.Content = 'SLAMs: ON'
        $ui.BtnSlam.Background = Get-Brush '#A855F7'
        $ui.BtnSlam.BorderBrush = Get-Brush '#F59E0B'
        $ui.BtnSlam.Foreground = Get-Brush '#FFFFFF'
    } else {
        $ui.BtnSlam.Content = 'SLAMs: OFF'
        $ui.BtnSlam.Background = Get-Brush '#252C3A'
        $ui.BtnSlam.BorderBrush = Get-Brush '#2A3142'
        $ui.BtnSlam.Foreground = Get-Brush '#E5E7EB'
    }
}

function Get-SlamStateFromReply {
    param([string]$Reply)
    if ($Reply -match 'SLAM_ENABLED=1') { return $true }
    if ($Reply -match 'SLAM_ENABLED=0') { return $false }
    return $null
}

function Save-SlamSetting {
    param([bool]$On)
    # Reads manager-settings.json fresh so other saved keys (workshop maps, fun modes) are kept.
    try {
        $obj = $null
        if (Test-Path -LiteralPath $script:SettingsPath) {
            try { $obj = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json } catch { $obj = $null }
        }
        if ($null -eq $obj) { return }
        $obj | Add-Member -NotePropertyName slamEnabled -NotePropertyValue $On -Force
        $json = $obj | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText($script:SettingsPath, $json, (New-Object System.Text.UTF8Encoding $false))
    } catch {
        Write-Log ('Could not save SLAM setting: ' + $_.Exception.Message)
    }
}

function Get-SavedSlamSetting {
    try {
        if (Test-Path -LiteralPath $script:SettingsPath) {
            $saved = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json
            if ($saved.PSObject.Properties['slamEnabled'] -and $null -ne $saved.slamEnabled) { return [bool]$saved.slamEnabled }
        }
    } catch { }
    return $true
}

function Sync-SlamButton {
    if (@(Get-DedicatedServerProcesses).Count -eq 0) {
        Set-SlamButtonState (Get-SavedSlamSetting)
        return
    }
    $state = Invoke-RconResult -Command 'css_slam_enabled'
    if (-not $state.Ok) {
        Set-SlamButtonState (Get-SavedSlamSetting)
        return
    }
    $parsed = Get-SlamStateFromReply ([string]$state.Reply)
    if ($null -eq $parsed) {
        Set-SlamButtonState (Get-SavedSlamSetting)
        return
    }
    Set-SlamButtonState ([bool]$parsed)
}

function Invoke-SlamToggle {
    $state = Invoke-RconResult -Command 'css_slam_enabled'
    if (-not $state.Ok) {
        Write-Log 'SLAM toggle failed: could not read the current state.'
        return
    }
    $currentlyOn = Get-SlamStateFromReply ([string]$state.Reply)
    if ($null -eq $currentlyOn) {
        Write-Log 'SLAM toggle failed: the server did not report SLAM_ENABLED=1 or SLAM_ENABLED=0.'
        return
    }
    $wantOn = -not [bool]$currentlyOn
    $cmd = 'css_slam_enabled 0'
    if ($wantOn) { $cmd = 'css_slam_enabled 1' }
    $result = Invoke-RconResult -Command $cmd
    if (-not $result.Ok) {
        Write-Log 'SLAM toggle failed: the on/off command did not succeed.'
        return
    }
    $confirmed = Get-SlamStateFromReply ([string]$result.Reply)
    if ($null -eq $confirmed -or [bool]$confirmed -ne $wantOn) {
        Write-Log ('SLAM toggle failed: server did not confirm the new state. Reply: ' + ([string]$result.Reply).Trim())
        return
    }
    Set-SlamButtonState $wantOn
    Save-SlamSetting $wantOn
    if ($wantOn) {
        Write-Log 'SLAM tripmines are ON. Press E at a nearby wall to plant a laser tripmine.'
    } else {
        Write-Log 'SLAM tripmines are OFF.'
    }
}

function Get-XrayStateFromReply {
    param([string]$Reply)
    if ($Reply -match 'XRAY_ALL=1') { return $true }
    if ($Reply -match 'XRAY_ALL=0') { return $false }
    return $null
}

function Sync-XrayButton {
    if (@(Get-DedicatedServerProcesses).Count -eq 0) {
        Set-XrayButtonState $false
        return
    }
    $state = Invoke-RconResult -Command 'css_xray_all'
    if (-not $state.Ok) {
        Set-XrayButtonState $false
        return
    }
    $parsed = Get-XrayStateFromReply ([string]$state.Reply)
    if ($null -eq $parsed) {
        Set-XrayButtonState $false
        return
    }
    Set-XrayButtonState ([bool]$parsed)
}

function Invoke-XrayToggle {
    $state = Invoke-RconResult -Command 'css_xray_all'
    if (-not $state.Ok) {
        Write-Log 'X-Ray toggle failed: could not read the current state.'
        return
    }
    $currentlyOn = Get-XrayStateFromReply ([string]$state.Reply)
    if ($null -eq $currentlyOn) {
        Write-Log 'X-Ray toggle failed: the server did not report XRAY_ALL=1 or XRAY_ALL=0.'
        return
    }
    $wantOn = -not [bool]$currentlyOn
    $cmd = 'css_xray_all 0'
    if ($wantOn) { $cmd = 'css_xray_all 1' }
    $result = Invoke-RconResult -Command $cmd
    if (-not $result.Ok) {
        Write-Log 'X-Ray toggle failed: the on/off command did not succeed.'
        return
    }
    $confirmed = Get-XrayStateFromReply ([string]$result.Reply)
    if ($null -eq $confirmed -or [bool]$confirmed -ne $wantOn) {
        Write-Log ('X-Ray toggle failed: server did not confirm the new state. Reply: ' + ([string]$result.Reply).Trim())
        return
    }
    Set-XrayButtonState $wantOn
    if ($wantOn) {
        Write-Log 'X-Ray through walls is ON for everyone.'
    } else {
        Write-Log 'X-Ray through walls is OFF.'
    }
}

function Send-CustomCommand {
    $cmd = [string]$ui.TxtCommand.Text
    if ([string]::IsNullOrWhiteSpace($cmd)) { return }
    Invoke-Rcon $cmd.Trim()
    $ui.TxtCommand.Clear()
}


# ---------------------------------------------------------------------------
# Fun modes: weapon rules, deathmatch grenades, gravity
# ---------------------------------------------------------------------------
$script:WeaponCategories = [ordered]@{
    awp      = @{ Control = 'ChkWpnAwp';      Label = 'AWP';          Weapons = @('weapon_awp') }
    auto     = @{ Control = 'ChkWpnAuto';     Label = 'Auto-Snipers'; Weapons = @('weapon_scar20', 'weapon_g3sg1') }
    scout    = @{ Control = 'ChkWpnScout';    Label = 'Scout';        Weapons = @('weapon_ssg08') }
    rifles   = @{ Control = 'ChkWpnRifles';   Label = 'Rifles';       Weapons = @('weapon_ak47', 'weapon_m4a1', 'weapon_m4a1_silencer', 'weapon_aug', 'weapon_sg556', 'weapon_famas', 'weapon_galilar') }
    smgs     = @{ Control = 'ChkWpnSmgs';     Label = 'SMGs';         Weapons = @('weapon_mp9', 'weapon_mac10', 'weapon_mp7', 'weapon_mp5sd', 'weapon_ump45', 'weapon_p90', 'weapon_bizon') }
    shotguns = @{ Control = 'ChkWpnShotguns'; Label = 'Shotguns';     Weapons = @('weapon_nova', 'weapon_xm1014', 'weapon_mag7', 'weapon_sawedoff') }
    heavy    = @{ Control = 'ChkWpnHeavy';    Label = 'Heavy / MGs';  Weapons = @('weapon_m249', 'weapon_negev') }
    pistols  = @{ Control = 'ChkWpnPistols';  Label = 'Pistols';      Weapons = @('weapon_glock', 'weapon_hkp2000', 'weapon_usp_silencer', 'weapon_p250', 'weapon_elite', 'weapon_fiveseven', 'weapon_tec9', 'weapon_cz75a', 'weapon_deagle', 'weapon_revolver') }
    zeus     = @{ Control = 'ChkWpnZeus';     Label = 'Zeus';         Weapons = @('weapon_taser') }
}
$script:OtherPistols = @('weapon_glock', 'weapon_hkp2000', 'weapon_usp_silencer', 'weapon_p250', 'weapon_elite', 'weapon_fiveseven', 'weapon_tec9', 'weapon_cz75a', 'weapon_revolver')
$script:WeaponRestrictConfig = Join-Path $script:RootDir 'game\csgo\addons\counterstrikesharp\configs\plugins\WeaponRestrict\WeaponRestrict.json'

$script:Fun = [ordered]@{
    preset        = 'Standard (All Weapons)'
    allowed       = [ordered]@{ awp = $true; auto = $true; scout = $true; rifles = $true; smgs = $true; shotguns = $true; heavy = $true; pistols = $true; zeus = $true }
    extraBlocked  = @()
    ctPrimary     = ''
    tPrimary      = ''
    ctSecondary   = 'weapon_hkp2000'
    tSecondary    = 'weapon_glock'
    buyAnywhere   = 1
    buyTime       = -1
    dmRandom      = 0
    nadeHE        = $false
    nadeFlash     = $false
    nadeSmoke     = $false
    nadeMolly     = $false
    nadeInfinite  = $false
    gravity       = 800
    airAccelerate = 12
    noSpread      = 0
    playerSpeed   = 1.0
}

function Get-FunBlockedWeapons {
    $blocked = New-Object System.Collections.Generic.List[string]
    foreach ($k in $script:WeaponCategories.Keys) {
        if (-not [bool]$script:Fun.allowed[$k]) {
            foreach ($w in $script:WeaponCategories[$k].Weapons) { if (-not $blocked.Contains($w)) { [void]$blocked.Add($w) } }
        }
    }
    foreach ($w in @($script:Fun.extraBlocked)) {
        if ($w -and -not $blocked.Contains([string]$w)) { [void]$blocked.Add([string]$w) }
    }
    return @($blocked)
}

function Get-ProhibitedItemIndexes {
    $map = @{
        'weapon_deagle' = 1
        'weapon_elite' = 2
        'weapon_fiveseven' = 3
        'weapon_glock' = 4
        'weapon_ak47' = 7
        'weapon_aug' = 8
        'weapon_awp' = 9
        'weapon_famas' = 10
        'weapon_g3sg1' = 11
        'weapon_galilar' = 13
        'weapon_m249' = 14
        'weapon_m4a1' = 16
        'weapon_mac10' = 17
        'weapon_p90' = 19
        'weapon_mp5sd' = 23
        'weapon_ump45' = 24
        'weapon_xm1014' = 25
        'weapon_bizon' = 26
        'weapon_mag7' = 27
        'weapon_negev' = 28
        'weapon_sawedoff' = 29
        'weapon_tec9' = 30
        'weapon_taser' = 31
        'weapon_hkp2000' = 32
        'weapon_mp7' = 33
        'weapon_mp9' = 34
        'weapon_nova' = 35
        'weapon_p250' = 36
        'weapon_scar20' = 38
        'weapon_sg556' = 39
        'weapon_ssg08' = 40
        'weapon_m4a1_silencer' = 60
        'weapon_usp_silencer' = 61
        'weapon_cz75a' = 63
        'weapon_revolver' = 64
    }
    $ids = New-Object System.Collections.Generic.List[int]
    foreach ($w in @(Get-FunBlockedWeapons)) {
        if ($map.ContainsKey([string]$w)) {
            $id = [int]$map[[string]$w]
            if (-not $ids.Contains($id)) { [void]$ids.Add($id) }
        }
    }
    $sorted = @($ids | Sort-Object)
    return ($sorted -join ',')
}
function Get-BuyAllowGuns {
    # Category bitmask: pistols 1, SMGs 2, rifles 4, shotguns 8, snipers 16, heavy 32.
    # A category stays purchasable if any weapon in it is still allowed.
    $mask = 0
    if ([bool]$script:Fun.allowed.pistols) { $mask += 1 }
    if ([bool]$script:Fun.allowed.smgs) { $mask += 2 }
    if ([bool]$script:Fun.allowed.rifles) { $mask += 4 }
    if ([bool]$script:Fun.allowed.shotguns) { $mask += 8 }
    if ([bool]$script:Fun.allowed.awp -or [bool]$script:Fun.allowed.auto -or [bool]$script:Fun.allowed.scout) { $mask += 16 }
    if ([bool]$script:Fun.allowed.heavy) { $mask += 32 }
    return $mask
}

function Get-FunGrenadeStrings {
    $ct = New-Object System.Collections.Generic.List[string]
    $t = New-Object System.Collections.Generic.List[string]
    if ($script:Fun.nadeHE) { [void]$ct.Add('weapon_hegrenade'); [void]$t.Add('weapon_hegrenade') }
    if ($script:Fun.nadeFlash) { [void]$ct.Add('weapon_flashbang'); [void]$t.Add('weapon_flashbang') }
    if ($script:Fun.nadeSmoke) { [void]$ct.Add('weapon_smokegrenade'); [void]$t.Add('weapon_smokegrenade') }
    if ($script:Fun.nadeMolly) { [void]$ct.Add('weapon_incgrenade'); [void]$t.Add('weapon_molotov') }
    return @{ ct = ($ct -join ' '); t = ($t -join ' ') }
}

function Get-FunCfgLines {
    $g = Get-FunGrenadeStrings
    $inf = 0
    if ($script:Fun.nadeInfinite) { $inf = 2 }
    $nadeLimit = 1
    if ($g.ct -or $g.t) { $nadeLimit = 4 }
    $lines = @(
        '// Fun modes (weapons, grenades, gravity) - written by CS2 Server Manager'
        ('mp_ct_default_primary "' + $script:Fun.ctPrimary + '"')
        ('mp_t_default_primary "' + $script:Fun.tPrimary + '"')
        ('mp_ct_default_secondary "' + $script:Fun.ctSecondary + '"')
        ('mp_t_default_secondary "' + $script:Fun.tSecondary + '"')
        ('mp_buy_anywhere ' + [int]$script:Fun.buyAnywhere)
        ('mp_buytime ' + $script:Fun.buyTime)
        ('mp_dm_buyrandomweapons ' + [int]$script:Fun.dmRandom)
        ('ammo_grenade_limit_total ' + $nadeLimit)
        ('ammo_grenade_limit_default ' + $(if ($g.ct -or $g.t) { 1 } else { 0 }))
        ('ammo_grenade_limit_flashbang ' + $(if ($script:Fun.nadeFlash) { 2 } else { 1 }))
        ('mp_ct_default_grenades "' + $g.ct + '"')
        ('mp_t_default_grenades "' + $g.t + '"')
        ('sv_infinite_ammo ' + $inf)
        ('mp_buy_allow_guns ' + (Get-BuyAllowGuns))
        ('sv_gravity ' + [int]$script:Fun.gravity)
        ('sv_airaccelerate ' + $script:Fun.airAccelerate)
        '// Natural CS2 movement. Resets Quake workshop map cvars that otherwise persist across map changes.'
        'sv_maxspeed 320'
        'sv_accelerate 5.5'
        'sv_friction 5.2'
        'sv_stopspeed 80'
        'sv_staminamax 80'
        'sv_staminajumpcost 0.08'
        'sv_staminalandcost 0.05'
        'sv_staminarecoveryrate 60'
        'sv_enablebunnyhopping 0'
        'sv_autobunnyhopping 0'
        ('weapon_accuracy_nospread ' + [int]$script:Fun.noSpread)
        ('mp_items_prohibited "' + (Get-ProhibitedItemIndexes) + '"')
    )
    return $lines
}

function Get-FunSettingsObject {
    $allowed = [ordered]@{}
    foreach ($k in $script:WeaponCategories.Keys) { $allowed[$k] = [bool]$script:Fun.allowed[$k] }
    return [pscustomobject]@{
        preset        = [string]$script:Fun.preset
        allowed       = [pscustomobject]$allowed
        extraBlocked  = @($script:Fun.extraBlocked)
        ctPrimary     = [string]$script:Fun.ctPrimary
        tPrimary      = [string]$script:Fun.tPrimary
        ctSecondary   = [string]$script:Fun.ctSecondary
        tSecondary    = [string]$script:Fun.tSecondary
        buyAnywhere   = [int]$script:Fun.buyAnywhere
        buyTime       = $script:Fun.buyTime
        dmRandom      = [int]$script:Fun.dmRandom
        nadeHE        = [bool]$script:Fun.nadeHE
        nadeFlash     = [bool]$script:Fun.nadeFlash
        nadeSmoke     = [bool]$script:Fun.nadeSmoke
        nadeMolly     = [bool]$script:Fun.nadeMolly
        nadeInfinite  = [bool]$script:Fun.nadeInfinite
        gravity       = [int]$script:Fun.gravity
        airAccelerate = $script:Fun.airAccelerate
        noSpread      = [int]$script:Fun.noSpread
        playerSpeed   = [Math]::Round([double]$script:Fun.playerSpeed, 1)
    }
}

function Save-WeaponRestrictConfig {
    # Keeps the restrictions after a map change or server restart.
    try {
        $dir = Split-Path -Parent $script:WeaponRestrictConfig
        if (-not (Test-Path -LiteralPath (Split-Path -Parent (Split-Path -Parent $dir)))) { return }
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $limits = [ordered]@{}
        foreach ($w in (Get-FunBlockedWeapons)) { $limits[$w] = 0 }
        $cfg = [ordered]@{
            MessagePrefix          = '{Color.Orange}[Weapon Rules] '
            RestrictMessage        = '{Color.LightPurple}{0}{Color.Default} is currently restricted to {Color.LightRed}{1}{Color.Default} per team.'
            DisabledMessage        = '{Color.LightPurple}{0}{Color.Default} is {Color.LightRed}turned off{Color.Default} on this server right now.'
            MessageCooldownSeconds = 4
            DefaultConfig          = [ordered]@{ WeaponQuotas = [ordered]@{}; WeaponLimits = $limits }
            DoTeamCheck            = $false
            AllowPickup            = $false
            RestrictWarmup         = $true
            VIPFlag                = ''
            MapConfigs             = [ordered]@{}
            ConfigVersion          = 5
        }
        $json = [pscustomobject]$cfg | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($script:WeaponRestrictConfig, $json, (New-Object System.Text.UTF8Encoding $false))
    } catch {
        Write-Log ('Could not save WeaponRestrict config: ' + $_.Exception.Message)
    }
}


function Save-FunLoadoutFiles {
    # Deathmatch runs gamemode_deathmatch.cfg AFTER server.cfg and resets the default weapons,
    # so the fun-mode weapon lines are also written to gamemode_deathmatch_server.cfg, which runs last.
    try {
        $modeCfg = Join-Path $script:CfgGameDir 'gamemode_deathmatch_server.cfg'
        if (Test-Path -LiteralPath $script:CfgGameDir) {
            $lines = @('// Fun modes - written by CS2 Server Manager. Runs after gamemode_deathmatch.cfg.')
            foreach ($l in (Get-FunCfgLines)) {
                if ($l -like '//*') { continue }
                if ($l -like 'mp_dm_buyrandomweapons*') { continue }
                $lines += $l
            }
            [System.IO.File]::WriteAllLines($modeCfg, $lines, (New-Object System.Text.UTF8Encoding $false))
        }
    } catch {
        Write-Log ('Could not write gamemode_deathmatch_server.cfg: ' + $_.Exception.Message)
    }
    try {
        $dir = Join-Path $script:RootDir 'game\csgo\addons\counterstrikesharp\configs\plugins\FunLoadout'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $force = @('Flying Scoutsman','AWP Only','Desert Eagle Only','Pistols Only','Knives Only') -contains [string]$script:Fun.preset
        $obj = [ordered]@{
            ForceLoadout = [bool]$force
            CtPrimary    = [string]$script:Fun.ctPrimary
            TPrimary     = [string]$script:Fun.tPrimary
            CtSecondary  = [string]$script:Fun.ctSecondary
            TSecondary   = [string]$script:Fun.tSecondary
            NadeHE       = [bool]$script:Fun.nadeHE
            NadeFlash    = [bool]$script:Fun.nadeFlash
            NadeSmoke    = [bool]$script:Fun.nadeSmoke
            NadeMolly    = [bool]$script:Fun.nadeMolly
            InfiniteAmmo = [bool]$script:Fun.nadeInfinite
        }
        $json = [pscustomobject]$obj | ConvertTo-Json
        [System.IO.File]::WriteAllText((Join-Path $dir 'FunLoadout.json'), $json, (New-Object System.Text.UTF8Encoding $false))
    } catch {
        Write-Log ('Could not write FunLoadout config: ' + $_.Exception.Message)
    }
}
function Save-FunState {
    # Writes manager-settings.json (keeping every other saved key) and server.cfg.
    try {
        $obj = $null
        if (Test-Path -LiteralPath $script:SettingsPath) {
            try { $obj = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json } catch { $obj = $null }
        }
        if ($null -eq $obj) { $obj = Get-SettingsObject }
        $obj | Add-Member -NotePropertyName funModes -NotePropertyValue (Get-FunSettingsObject) -Force
        $json = $obj | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText($script:SettingsPath, $json, (New-Object System.Text.UTF8Encoding $false))
    } catch {
        Write-Log ('Could not save fun mode settings: ' + $_.Exception.Message)
    }
    try {
        $cfgPath = $script:CfgRoot
        $existing = @()
        if (Test-Path -LiteralPath $cfgPath) { $existing = @([System.IO.File]::ReadAllLines($cfgPath)) }
        $kept = New-Object System.Collections.Generic.List[string]
        $funKeys = @('mp_ct_default_primary','mp_t_default_primary','mp_ct_default_secondary','mp_t_default_secondary','mp_buy_anywhere','mp_buytime','mp_dm_buyrandomweapons','ammo_grenade_limit_total','ammo_grenade_limit_default','ammo_grenade_limit_flashbang','mp_buy_allow_guns','mp_ct_default_grenades','mp_t_default_grenades','sv_infinite_ammo','sv_gravity','sv_airaccelerate','weapon_accuracy_nospread','mp_items_prohibited')
        foreach ($line in $existing) {
            if ($line -like '// Fun modes*') { continue }
            $trim = $line.Trim()
            $drop = $false
            foreach ($k in $funKeys) {
                if ($trim -eq $k -or $trim.StartsWith($k + ' ')) { $drop = $true; break }
            }
            if ($drop) { continue }
            [void]$kept.Add($line)
        }
        while ($kept.Count -gt 0 -and [string]::IsNullOrWhiteSpace($kept[$kept.Count - 1])) { $kept.RemoveAt($kept.Count - 1) }
        [void]$kept.Add('')
        foreach ($l in (Get-FunCfgLines)) { [void]$kept.Add($l) }
        [void]$kept.Add('')
        [System.IO.File]::WriteAllLines($cfgPath, $kept, (New-Object System.Text.UTF8Encoding $false))
        if (Test-Path -LiteralPath $script:CfgGameDir) {
            Copy-Item -LiteralPath $cfgPath -Destination $script:CfgGame -Force
        }
    } catch {
        Write-Log ('Could not save fun modes to server.cfg: ' + $_.Exception.Message)
    }
    Save-WeaponRestrictConfig
    Save-FunLoadoutFiles
}

function Import-FunState {
    if (-not (Test-Path -LiteralPath $script:SettingsPath)) { return }
    try {
        $s = [System.IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json
        if (-not $s.PSObject.Properties['funModes'] -or $null -eq $s.funModes) { return }
        $f = $s.funModes
        foreach ($k in @($script:Fun.Keys)) {
            if ($k -eq 'allowed') { continue }
            if ($f.PSObject.Properties[$k] -and $null -ne $f.$k) {
                if ($k -eq 'extraBlocked') { $script:Fun.extraBlocked = @($f.extraBlocked | Where-Object { $_ }) }
                else { $script:Fun[$k] = $f.$k }
            }
        }
        if ($f.PSObject.Properties['allowed'] -and $null -ne $f.allowed) {
            foreach ($k in $script:WeaponCategories.Keys) {
                if ($f.allowed.PSObject.Properties[$k]) { $script:Fun.allowed[$k] = [bool]$f.allowed.$k }
            }
        }
    } catch {
        Write-Log ('Could not read saved fun mode settings: ' + $_.Exception.Message)
    }
}

function Update-FunControls {
    try { $script:Fun.playerSpeed = Get-SpeedValue ([double]$script:Fun.playerSpeed) } catch { $script:Fun.playerSpeed = 1.0 }
    $script:FunUiLoading = $true
    try {
        foreach ($k in $script:WeaponCategories.Keys) {
            $ui[$script:WeaponCategories[$k].Control].IsChecked = [bool]$script:Fun.allowed[$k]
        }
        $ui.ChkNadeHE.IsChecked = [bool]$script:Fun.nadeHE
        $ui.ChkNadeFlash.IsChecked = [bool]$script:Fun.nadeFlash
        $ui.ChkNadeSmoke.IsChecked = [bool]$script:Fun.nadeSmoke
        $ui.ChkNadeMolly.IsChecked = [bool]$script:Fun.nadeMolly
        $ui.ChkNadeInfinite.IsChecked = [bool]$script:Fun.nadeInfinite
        $ui.SldGravity.Value = [double]$script:Fun.gravity
        Update-GravityReadout
        $ui.SldSpeed.Value = [double]$script:Fun.playerSpeed
        Update-SpeedReadout
        $ui.TxtFunPreset.Text = 'Current preset: ' + [string]$script:Fun.preset
    } finally {
        $script:FunUiLoading = $false
    }
}

function Get-GravityLabel {
    param([int]$Value)
    switch ($Value) {
        200 { return '200 (Moon)' }
        230 { return '230 (Flying Scoutsman)' }
        400 { return '400 (Low)' }
        800 { return '800 (Normal)' }
    }
    if ($Value -lt 800) { return [string]$Value + ' (Low)' }
    if ($Value -gt 800) { return [string]$Value + ' (High)' }
    return [string]$Value
}

function Update-GravityReadout {
    $v = [int][Math]::Round([double]$ui.SldGravity.Value / 10) * 10
    $ui.TxtGravityValue.Text = Get-GravityLabel $v
}

function Invoke-RconBatch {
    # Sends several commands over one RCON connection. Returns $true if sent.
    param([string[]]$Commands, [string]$Label)
    $procs = @(Get-DedicatedServerProcesses)
    if ($procs.Count -eq 0) {
        Write-Log ($Label + ': server is stopped, so the change was saved and will apply the next time the server starts.')
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($script:RconPassword)) {
        Write-Log ($Label + ': no RCON password is saved yet. Click Save Settings, then restart the server.')
        return $false
    }
    $client = $null
    foreach ($candidate in (Get-RconCandidateHosts)) {
        $tryClient = New-Object SourceRconClient
        try { $tryClient.Connect($candidate, $script:RconPort, 1500); $client = $tryClient; break } catch { $tryClient.Dispose() }
    }
    if ($null -eq $client) {
        Write-Log ($Label + ': could not reach the server console on port ' + $script:RconPort + '. The change is saved for the next start.')
        return $false
    }
    try {
        if (-not $client.Authenticate($script:RconPassword)) {
            Write-Log ($Label + ': RCON login failed. Restart the server from this manager so it picks up the saved password.')
            return $false
        }
        $problems = @()
        foreach ($c in $Commands) {
            $reply = $client.Execute($c)
            if ($reply -and ($reply -match 'Unknown command|not found|No plugin|Exception|error')) {
                $problems += ($c + ' -> ' + $reply.Trim())
            }
        }
        if ($problems.Count -gt 0) {
            foreach ($p in $problems) { Write-Log ('  ' + $p) }
        }
        return $true
    } catch {
        Write-Log ($Label + ': RCON error: ' + $_.Exception.Message)
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-WeaponRuleCommands {
    param([switch]$ReloadPlugin)
    $cmds = New-Object System.Collections.Generic.List[string]
    if ($ReloadPlugin) { [void]$cmds.Add('css_plugins reload WeaponRestrict') }
    $blocked = @(Get-FunBlockedWeapons)
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($k in $script:WeaponCategories.Keys) { foreach ($w in $script:WeaponCategories[$k].Weapons) { [void]$all.Add($w) } }
    foreach ($w in @($script:Fun.extraBlocked)) { if ($w -and -not $all.Contains([string]$w)) { [void]$all.Add([string]$w) } }
    foreach ($w in $all) {
        if ($blocked -contains $w) { [void]$cmds.Add('css_restrictweapon ' + $w + ' limit 0') }
        else { [void]$cmds.Add('css_restrictweapon ' + $w + ' none') }
    }
    return @($cmds)
}

function Read-WeaponChecks {
    foreach ($k in $script:WeaponCategories.Keys) {
        $script:Fun.allowed[$k] = [bool]$ui[$script:WeaponCategories[$k].Control].IsChecked
    }
}

function Update-WeaponStatusText {
    $blocked = @(Get-FunBlockedWeapons)
    if ($blocked.Count -eq 0) { $ui.TxtWeaponStatus.Text = 'All weapons are allowed.' }
    else { $ui.TxtWeaponStatus.Text = 'Blocked right now: ' + ($blocked -join ', ') }
}

function Invoke-ApplyWeaponRules {
    Read-WeaponChecks
    $script:Fun.extraBlocked = @()
    $script:Fun.preset = 'Custom weapon rules'
    Save-FunState
    $ruleCmds = @(Get-WeaponRuleCommands) + @('mp_items_prohibited "' + (Get-ProhibitedItemIndexes) + '"') + @('mp_buy_allow_guns ' + (Get-BuyAllowGuns))
    $sent = Invoke-RconBatch -Commands $ruleCmds -Label 'Weapon rules'
    Update-FunControls
    Update-WeaponStatusText
    if ($sent) { Write-Log 'Weapon rules applied live and saved.' }
}

function Set-FunPreset {
    param([string]$Name)
    $all = [ordered]@{}
    foreach ($k in $script:WeaponCategories.Keys) { $all[$k] = $true }
    $script:Fun.extraBlocked = @()
    $script:Fun.preset = $Name
    $cmds = New-Object System.Collections.Generic.List[string]
    $scoutPhysics = $false

    switch ($Name) {
        'Standard (All Weapons)' {
            $script:Fun.allowed = $all
            $script:Fun.ctPrimary = ''; $script:Fun.tPrimary = ''
            $script:Fun.ctSecondary = 'weapon_hkp2000'; $script:Fun.tSecondary = 'weapon_glock'
            $script:Fun.buyAnywhere = 1; $script:Fun.buyTime = -1; $script:Fun.dmRandom = 0
            $script:Fun.gravity = 800; $script:Fun.airAccelerate = 12; $script:Fun.noSpread = 0
        }
        'Desert Eagle Only' {
            foreach ($k in $script:WeaponCategories.Keys) { $all[$k] = $false }
            $all.pistols = $true
            $script:Fun.allowed = $all
            $script:Fun.extraBlocked = @($script:OtherPistols)
            $script:Fun.ctPrimary = ''; $script:Fun.tPrimary = ''
            $script:Fun.ctSecondary = 'weapon_deagle'; $script:Fun.tSecondary = 'weapon_deagle'
            $script:Fun.buyAnywhere = 0; $script:Fun.buyTime = 0; $script:Fun.dmRandom = 0
        }
        'AWP Only' {
            foreach ($k in $script:WeaponCategories.Keys) { $all[$k] = ($k -eq 'awp') }
            $script:Fun.allowed = $all
            $script:Fun.ctPrimary = 'weapon_awp'; $script:Fun.tPrimary = 'weapon_awp'
            $script:Fun.ctSecondary = ''; $script:Fun.tSecondary = ''
            $script:Fun.buyAnywhere = 0; $script:Fun.buyTime = 0; $script:Fun.dmRandom = 0
        }
        'Flying Scoutsman' {
            foreach ($k in $script:WeaponCategories.Keys) { $all[$k] = ($k -eq 'scout') }
            $script:Fun.allowed = $all
            $script:Fun.ctPrimary = 'weapon_ssg08'; $script:Fun.tPrimary = 'weapon_ssg08'
            $script:Fun.ctSecondary = ''; $script:Fun.tSecondary = ''
            $script:Fun.buyAnywhere = 0; $script:Fun.buyTime = 0; $script:Fun.dmRandom = 0
            $script:Fun.gravity = 230; $script:Fun.airAccelerate = 477; $script:Fun.noSpread = 1
            $scoutPhysics = $true
        }
        'Pistols Only' {
            foreach ($k in $script:WeaponCategories.Keys) { $all[$k] = ($k -eq 'pistols') }
            $script:Fun.allowed = $all
            $script:Fun.ctPrimary = ''; $script:Fun.tPrimary = ''
            $script:Fun.ctSecondary = 'weapon_hkp2000'; $script:Fun.tSecondary = 'weapon_glock'
            $script:Fun.buyAnywhere = 1; $script:Fun.buyTime = -1; $script:Fun.dmRandom = 0
        }
        'Knives Only' {
            foreach ($k in $script:WeaponCategories.Keys) { $all[$k] = $false }
            $script:Fun.allowed = $all
            $script:Fun.ctPrimary = ''; $script:Fun.tPrimary = ''
            $script:Fun.ctSecondary = ''; $script:Fun.tSecondary = ''
            $script:Fun.buyAnywhere = 0; $script:Fun.buyTime = 0; $script:Fun.dmRandom = 0
        }
        default { Write-Log ('Unknown preset: ' + $Name); return }
    }
    if ($Name -ne 'Standard (All Weapons)' -and $Name -ne 'Flying Scoutsman' -and [int]$script:Fun.gravity -ne 230) {
        # Other weapon presets leave the gravity slider alone.
    }
    if ($Name -ne 'Flying Scoutsman' -and [int]$script:Fun.airAccelerate -eq 477 -and [int]$script:Fun.gravity -ne 230) {
        $script:Fun.airAccelerate = 12
        $script:Fun.noSpread = 0
    }
    Save-FunState
    foreach ($l in (Get-FunCfgLines)) {
        if ($l -like '//*') { continue }
        if ($l -like 'mp_ct_default_grenades*' -or $l -like 'mp_t_default_grenades*' -or $l -like 'ammo_grenade*' -or $l -like 'sv_infinite_ammo*') { continue }
        [void]$cmds.Add($l)
    }
    foreach ($c in (Get-WeaponRuleCommands)) { [void]$cmds.Add($c) }
    [void]$cmds.Add('mp_restartgame 1')
    $sent = Invoke-RconBatch -Commands @($cmds) -Label $Name
    Update-FunControls
    Update-WeaponStatusText
    if ($sent) { Write-Log ('Preset applied live: ' + $Name + '. The round was restarted so everyone respawns with the new weapons.') }
    else { Write-Log ('Preset saved: ' + $Name + '.') }
}

function Invoke-ApplyGrenades {
    $script:Fun.nadeHE = [bool]$ui.ChkNadeHE.IsChecked
    $script:Fun.nadeFlash = [bool]$ui.ChkNadeFlash.IsChecked
    $script:Fun.nadeSmoke = [bool]$ui.ChkNadeSmoke.IsChecked
    $script:Fun.nadeMolly = [bool]$ui.ChkNadeMolly.IsChecked
    $script:Fun.nadeInfinite = [bool]$ui.ChkNadeInfinite.IsChecked
    Save-FunState
    $g = Get-FunGrenadeStrings
    $cmds = @()
    foreach ($l in (Get-FunCfgLines)) {
        if ($l -like 'mp_ct_default_grenades*' -or $l -like 'mp_t_default_grenades*' -or $l -like 'ammo_grenade*' -or $l -like 'sv_infinite_ammo*') { $cmds += $l }
    }
    $cmds += 'css_funloadout_apply'
    if ($script:Fun.nadeInfinite -and -not [bool]$ui.ChkCheats.IsChecked) {
        Write-Log 'Infinite ammo is handled by FunLoadout, so Practice / Cheats does not need to be on.'
    }
    $sent = Invoke-RconBatch -Commands $cmds -Label 'Deathmatch grenades'
    $desc = @()
    if ($g.t) { $desc = @($g.t -split ' ') }
    if ($sent) {
        if ($desc.Count -gt 0) { Write-Log ('Deathmatch grenades applied live and saved: ' + ($desc -join ', ') + '. Enabled grenades were also given to players who are alive now.') }
        else { Write-Log 'Deathmatch grenades turned off and saved.' }
    }
}

function Get-SpeedValue {
    param([double]$Value)
    if ([double]::IsNaN($Value)) { $Value = 1.0 }
    if ($Value -lt 0.5) { $Value = 0.5 }
    if ($Value -gt 3.0) { $Value = 3.0 }
    return [Math]::Round($Value, 1)
}

function Format-SpeedNumber {
    param([double]$Value)
    return (Get-SpeedValue $Value).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-SpeedLabel {
    param([double]$Value)
    $v = Get-SpeedValue $Value
    $n = Format-SpeedNumber $v
    if ([Math]::Abs($v - 1.0) -lt 0.001) { return $n + 'x (Normal)' }
    if ($v -lt 1.0) { return $n + 'x (Slow)' }
    if ($v -lt 2.0) { return $n + 'x (Fast)' }
    return $n + 'x (Turbo)'
}

function Update-SpeedReadout {
    $ui.TxtSpeedValue.Text = Get-SpeedLabel ([double]$ui.SldSpeed.Value)
}

function Save-PlayerSpeedConfig {
    # The PlayerSpeed plugin reads this file when it loads, so the speed survives a server restart.
    try {
        $dir = Join-Path $script:RootDir 'game\csgo\addons\counterstrikesharp\configs\plugins\PlayerSpeed'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $json = '{ "multiplier": ' + (Format-SpeedNumber ([double]$script:Fun.playerSpeed)) + ' }'
        [System.IO.File]::WriteAllText((Join-Path $dir 'PlayerSpeed.json'), $json, (New-Object System.Text.UTF8Encoding $false))
    } catch {
        Write-Log ('Could not save PlayerSpeed config: ' + $_.Exception.Message)
    }
}

function Set-PlayerSpeedLive {
    param([double]$Value, [string]$Source)
    $v = Get-SpeedValue $Value
    $script:Fun.playerSpeed = $v
    Save-FunState
    Save-PlayerSpeedConfig
    $sent = Invoke-RconBatch -Commands @('css_player_speed ' + (Format-SpeedNumber $v)) -Label 'Player Speed'
    Update-FunControls
    if ($sent) { Write-Log ('Player speed set live to ' + (Get-SpeedLabel $v) + ' and saved.') }
}

function Sync-PlayerSpeedOnStart {
    # Re-applies the saved player speed when the manager opens and after the server starts.
    try {
        if (@(Get-DedicatedServerProcesses).Count -eq 0) { return }
        if ([string]::IsNullOrWhiteSpace($script:RconPassword)) { return }
        $v = Get-SpeedValue ([double]$script:Fun.playerSpeed)
        Save-PlayerSpeedConfig
        [void](Invoke-RconBatch -Commands @('css_player_speed ' + (Format-SpeedNumber $v)) -Label 'Player Speed')
        if ([Math]::Abs($v - 1.0) -gt 0.001) { Write-Log ('Saved player speed re-applied: ' + (Get-SpeedLabel $v) + '.') }
    } catch { Write-Log ('Player speed sync failed: ' + $_.Exception.Message) }
}

function Set-GravityLive {
    param([int]$Value, [string]$Source)
    if ($Value -lt 100) { $Value = 100 }
    if ($Value -gt 1200) { $Value = 1200 }
    $Value = [int][Math]::Round($Value / 10) * 10
    $script:Fun.gravity = $Value
    if ($Value -ne 230 -and [int]$script:Fun.airAccelerate -eq 477) {
        # leaving Flying Scoutsman air control when gravity moves away from 230
        $script:Fun.airAccelerate = 12
        $script:Fun.noSpread = 0
    }
    Save-FunState
    $cmds = @('sv_gravity ' + $Value)
    if ([int]$script:Fun.airAccelerate -ne 477) { $cmds += @('sv_airaccelerate ' + $script:Fun.airAccelerate, 'weapon_accuracy_nospread ' + [int]$script:Fun.noSpread) }
    $sent = Invoke-RconBatch -Commands $cmds -Label 'Gravity'
    Update-FunControls
    if ($sent) { Write-Log ('Gravity set live to ' + (Get-GravityLabel $Value) + ' and saved to server.cfg.') }
}

# ---------------------------------------------------------------------------
# Map preview screenshots
# Cached locally in <server folder>\map-previews:
#   map_<mapname>.jpg  built-in CS2 maps (from the game's own 1080p map screenshots)
#   ws_<id>.jpg        Workshop maps (Steam Workshop preview image)
# ---------------------------------------------------------------------------
$script:MapPreviewDir = Join-Path $script:ManagerDir 'map-previews'
$script:PreviewBitmaps = @{}
$script:PreviewJobs = @{}
$script:PreviewFailed = @{}
$script:PreviewPollTimer = $null
$script:BuiltInPreviewHover = ''
$script:WorkshopPreviewHover = ''

function Test-PreviewFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -lt 100) { return $false }
            $buf = New-Object byte[] 8
            [void]$fs.Read($buf, 0, 8)
        } finally { $fs.Dispose() }
        if ($buf[0] -eq 0xFF -and $buf[1] -eq 0xD8) { return $true }
        if ($buf[0] -eq 0x89 -and $buf[1] -eq 0x50 -and $buf[2] -eq 0x4E -and $buf[3] -eq 0x47) { return $true }
        return $false
    } catch { return $false }
}

function Get-PreviewBitmap {
    # Loads with OnLoad so the file on disk is never locked by WPF.
    param([string]$Path)
    if (-not (Test-PreviewFile $Path)) { return $null }
    try {
        $stamp = (Get-Item -LiteralPath $Path).LastWriteTimeUtc.Ticks
        $key = $Path + '|' + $stamp
        if ($script:PreviewBitmaps.ContainsKey($key)) { return $script:PreviewBitmaps[$key] }
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.CreateOptions = [System.Windows.Media.Imaging.BitmapCreateOptions]::IgnoreImageCache
        $bmp.UriSource = New-Object System.Uri($Path, [System.UriKind]::Absolute)
        $bmp.EndInit()
        $bmp.Freeze()
        $script:PreviewBitmaps[$key] = $bmp
        return $bmp
    } catch { return $null }
}

function Get-BuiltInPreviewPath {
    param([string]$MapName)
    if ([string]::IsNullOrWhiteSpace($MapName)) { return '' }
    return (Join-Path $script:MapPreviewDir ('map_' + $MapName + '.jpg'))
}

function Get-WorkshopPreviewPath {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return '' }
    return (Join-Path $script:MapPreviewDir ('ws_' + $Id + '.jpg'))
}

function Get-SelectedBuiltInMapName {
    $label = Get-ComboText $ui.CmbMap
    if ($label -and $script:MapMap.ContainsKey($label)) { return [string]$script:MapMap[$label] }
    return ''
}

function Show-BuiltInMapPreview {
    param([string]$Label, [switch]$Hover)
    try {
        if ([string]::IsNullOrWhiteSpace($Label)) { $Label = Get-ComboText $ui.CmbMap }
        $mapName = ''
        if ($Label -and $script:MapMap.ContainsKey($Label)) { $mapName = [string]$script:MapMap[$Label] }
        $bmp = $null
        if ($mapName) { $bmp = Get-PreviewBitmap (Get-BuiltInPreviewPath $mapName) }
        $ui.ImgMapPreview.Source = $bmp
        if ($bmp) { $ui.TxtMapPreviewMissing.Text = '' } else { $ui.TxtMapPreviewMissing.Text = 'No preview cached for this map' }
        if ($Label) { $ui.TxtMapPreviewCaption.Text = $Label } else { $ui.TxtMapPreviewCaption.Text = 'Map preview' }
        if ($Hover) {
            $ui.TxtMapPreviewSub.Text = 'Built-in CS2 map  |  hovering'
        } else {
            $ui.TxtMapPreviewSub.Text = 'Built-in CS2 map'
        }
    } catch { }
}

function Get-WorkshopPreviewTargetId {
    # The typed/pasted ID wins (same rule as Load Workshop Map), otherwise the list selection.
    $typed = Get-WorkshopIdFromText ([string]$ui.TxtWorkshopId.Text)
    if ($typed) { return $typed }
    if ($ui.CmbWorkshop.SelectedItem -and $ui.CmbWorkshop.SelectedItem.Tag) { return [string]$ui.CmbWorkshop.SelectedItem.Tag }
    return ''
}

function Show-WorkshopMapPreview {
    param([string]$Id, [switch]$Hover)
    try {
        if ([string]::IsNullOrWhiteSpace($Id)) { $Id = Get-WorkshopPreviewTargetId }
        if ([string]::IsNullOrWhiteSpace($Id)) {
            $ui.ImgWorkshopPreview.Source = $null
            $ui.TxtWorkshopPreviewMissing.Text = 'Pick a Workshop map to see its preview'
            $ui.TxtWorkshopPreviewCaption.Text = 'Workshop map preview'
            $ui.TxtWorkshopPreviewSub.Text = ''
            return
        }
        $entry = Find-WorkshopEntry $Id
        $name = ''
        if ($entry) { $name = [string]$entry.label }
        if ([string]::IsNullOrWhiteSpace($name)) { $name = 'Workshop map' }
        $bmp = Get-PreviewBitmap (Get-WorkshopPreviewPath $Id)
        $ui.ImgWorkshopPreview.Source = $bmp
        if ($bmp) {
            $ui.TxtWorkshopPreviewMissing.Text = ''
        } elseif ($script:PreviewJobs.ContainsKey($Id)) {
            $ui.TxtWorkshopPreviewMissing.Text = 'Loading preview from Steam...'
        } else {
            $ui.TxtWorkshopPreviewMissing.Text = 'Preview not available yet'
            Start-WorkshopPreviewFetch $Id
            if ($script:PreviewJobs.ContainsKey($Id)) { $ui.TxtWorkshopPreviewMissing.Text = 'Loading preview from Steam...'
            }
        }
        $ui.TxtWorkshopPreviewCaption.Text = $name
        $sub = 'Workshop ID ' + $Id
        if ($Hover) { $sub = $sub + '  |  hovering' }
        $ui.TxtWorkshopPreviewSub.Text = $sub
    } catch { }
}

function Update-MapPreviewThumbnails {
    # Small thumbnails inside the Map and Workshop dropdowns (stored on each item; tooltips stay disabled).
    try {
        foreach ($item in $ui.CmbMap.Items) {
            $label = [string]$item.Content
            if ($script:MapMap.ContainsKey($label)) {
                $item.ToolTip = Get-PreviewBitmap (Get-BuiltInPreviewPath ([string]$script:MapMap[$label]))
            }
            [System.Windows.Controls.ToolTipService]::SetIsEnabled($item, $false)
        }
    } catch { }
    try {
        foreach ($item in $ui.CmbWorkshop.Items) {
            if ($item.Tag) { $item.ToolTip = Get-PreviewBitmap (Get-WorkshopPreviewPath ([string]$item.Tag)) }
            [System.Windows.Controls.ToolTipService]::SetIsEnabled($item, $false)
        }
    } catch { }
}

function Start-WorkshopPreviewFetch {
    # Downloads a missing Workshop preview in a background runspace so the window never freezes (and never crashes offline).
    param([string]$Id)
    try {
        if ($Id -notmatch '^\d{5,20}$') { return }
        if ($script:PreviewJobs.ContainsKey($Id)) { return }
        if (Test-PreviewFile (Get-WorkshopPreviewPath $Id)) { return }
        if ($script:PreviewFailed.ContainsKey($Id)) {
            if (((Get-Date) - [datetime]$script:PreviewFailed[$Id]).TotalMinutes -lt 5) { return }
        }
        if (-not (Test-Path -LiteralPath $script:MapPreviewDir)) { New-Item -ItemType Directory -Path $script:MapPreviewDir -Force | Out-Null }
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript({
            param($Id, $Dest)
            $tmp = $Dest + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                $body = 'itemcount=1&publishedfileids[0]=' + $Id
                $resp = Invoke-RestMethod -Method Post -Uri 'https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/' -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 15
                $detail = @($resp.response.publishedfiledetails)[0]
                $url = ''
                if ($detail) { $url = [string]$detail.preview_url }
                if ([string]::IsNullOrWhiteSpace($url)) { return 'no-preview' }
                if ($url.Contains('?')) { $url = $url + '&imw=640&imh=360&ima=fit' } else { $url = $url + '?imw=640&imh=360&ima=fit' }
                Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 20
                $bytes = [System.IO.File]::ReadAllBytes($tmp)
                $jpeg = ($bytes.Length -gt 100) -and ($bytes[0] -eq 0xFF) -and ($bytes[1] -eq 0xD8)
                $png = ($bytes.Length -gt 100) -and ($bytes[0] -eq 0x89) -and ($bytes[1] -eq 0x50)
                if (-not ($jpeg -or $png)) { return 'bad-image' }
                Move-Item -LiteralPath $tmp -Destination $Dest -Force
                return 'ok'
            } catch {
                return 'error'
            } finally {
                if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            }
        }).AddArgument($Id).AddArgument((Get-WorkshopPreviewPath $Id))
        $handle = $ps.BeginInvoke()
        $script:PreviewJobs[$Id] = @{ ps = $ps; handle = $handle; rs = $rs }
        if ($null -eq $script:PreviewPollTimer) {
            $script:PreviewPollTimer = New-Object System.Windows.Threading.DispatcherTimer
            $script:PreviewPollTimer.Interval = [TimeSpan]::FromMilliseconds(400)
            $script:PreviewPollTimer.Add_Tick({ try { Complete-WorkshopPreviewFetches } catch { } })
        }
        $script:PreviewPollTimer.Start()
    } catch { }
}

function Complete-WorkshopPreviewFetches {
    $done = @()
    foreach ($id in @($script:PreviewJobs.Keys)) {
        $job = $script:PreviewJobs[$id]
        if (-not $job.handle.IsCompleted) { continue }
        $result = ''
        try { $result = [string](@($job.ps.EndInvoke($job.handle)) -join '') } catch { $result = 'error' }
        try { $job.ps.Dispose() } catch { }
        try { $job.rs.Close(); $job.rs.Dispose() } catch { }
        $done += $id
        if ((Test-PreviewFile (Get-WorkshopPreviewPath $id))) {
            $script:PreviewFailed.Remove($id)
        } else {
            $script:PreviewFailed[$id] = Get-Date
        }
    }
    foreach ($id in $done) { $script:PreviewJobs.Remove($id) }
    if ($done.Count -gt 0) {
        Update-WorkshopDropdown
        if (-not $script:MapPreviewHoverKey) { Show-MapPreview }
    }
    if ($script:PreviewJobs.Count -eq 0 -and $null -ne $script:PreviewPollTimer) { $script:PreviewPollTimer.Stop() }
}

function Start-MissingWorkshopPreviewFetches {
    # Quietly fill in previews for any saved Workshop map that has none cached yet.
    try {
        foreach ($e in $script:WorkshopMaps) {
            $id = [string]$e.id
            if (-not (Test-PreviewFile (Get-WorkshopPreviewPath $id))) { Start-WorkshopPreviewFetch $id }
        }
    } catch { }
}

function Register-MapPreviewHover {
    param($Item, [string]$Kind)
    if ($null -eq $Item) { return }
    if ($Kind -eq 'builtin') {
        $Item.Add_MouseEnter({ param($sender, $e) Update-MapPreviewFromHover $sender })
        $Item.Add_PreviewMouseMove({ param($sender, $e) Update-MapPreviewFromHover $sender })
    } else {
        $Item.Add_MouseEnter({ param($sender, $e) Update-MapPreviewFromHover $sender })
        $Item.Add_PreviewMouseMove({ param($sender, $e) Update-MapPreviewFromHover $sender })
    }
}

function Get-HoveredComboBoxItem {
    param($Source)
    $el = $Source
    while ($null -ne $el) {
        if ($el -is [System.Windows.Controls.ComboBoxItem] -or $el -is [System.Windows.Controls.ListBoxItem]) { return $el }
        if ($el -is [System.Windows.Media.Visual] -or $el -is [System.Windows.Media.Media3D.Visual3D]) {
            $el = [System.Windows.Media.VisualTreeHelper]::GetParent($el)
        } else {
            try { $el = [System.Windows.LogicalTreeHelper]::GetParent($el) } catch { $el = $null }
        }
    }
    return $null
}

function Update-MapPreviewFromHover {
    # Follows the mouse across the Maps list rows so browsing shows each map's screenshot.
    param($Source)
    try {
        $item = Get-HoveredComboBoxItem $Source
        if ($null -eq $item) { return }
        $owner = [System.Windows.Controls.ItemsControl]::ItemsControlFromItemContainer($item)
        if ($null -eq $owner) { return }
        if ([object]::ReferenceEquals($owner, $ui.LstMaps) -and $item.Tag) {
            $rec = $item.Tag
            if ($script:MapPreviewHoverKey -ne [string]$rec.key) {
                $script:MapPreviewHoverKey = [string]$rec.key
                Show-MapPreview -Record $rec -Hover
            }
        }
    } catch { }
}

function Initialize-MapPreviews {
    try {
        $script:MapThumbTemplate = $window.Resources['MapListThumbTemplate']
    } catch { }
    $window.Add_PreviewMouseMove({ param($sender, $e) Update-MapPreviewFromHover $e.OriginalSource })
    $ui.LstMaps.Add_SelectionChanged({
        try {
            if ($script:MapListUpdating) { return }
            $script:MapPreviewHoverKey = ''
            if ($ui.LstMaps.SelectedItem -and $ui.LstMaps.SelectedItem.Tag) {
                Select-MapRecord $ui.LstMaps.SelectedItem.Tag
            }
        } catch { }
    })
    $ui.LstMaps.Add_MouseLeave({ try { if ($script:MapPreviewHoverKey) { $script:MapPreviewHoverKey = ''; Show-MapPreview } } catch { } })
    $ui.TxtMapSearch.Add_TextChanged({ try { Update-WorkshopDropdown } catch { } })
    foreach ($c in $script:MapCategories) {
        $btn = $ui[$c.button]
        $btn.Tag = $c.key
        $btn.Add_Click({ param($sender, $e) try { Set-MapCategory ([string]$sender.Tag) } catch { Write-Log ('Map category failed: ' + $_.Exception.Message) } })
    }
    Update-WorkshopDropdown
    Start-MissingWorkshopPreviewFetches
}

# ---------------------------------------------------------------------------
# Init UI state
# ---------------------------------------------------------------------------
$script:RconPassword = ''
$script:ServerRunning = $false
$script:LanIp = Get-LanIPv4
$ui.TxtLocalConnect.Text = 'This PC: connect localhost:27015'
$ui.TxtLanConnect.Text = 'Other PCs (LAN): connect ' + $script:LanIp + ':27015'

Import-Settings
try { Update-ConnectLabels } catch { }
Import-WorkshopList
Import-FunState
try { Initialize-MapPreviews } catch { Write-Log ('Map previews could not be loaded: ' + $_.Exception.Message) }
Update-FunControls
Update-WeaponStatusText
Update-StatusBadge
Set-XrayButtonState $false
try { Sync-XrayButton } catch { Write-Log ('Could not read X-Ray state: ' + $_.Exception.Message) }
Set-SlamButtonState (Get-SavedSlamSetting)
try { Sync-SlamButton } catch { Write-Log ('Could not read SLAM state: ' + $_.Exception.Message) }
Write-Log 'CS2 Server Manager 1.1.0 ready.'
try { Sync-PlayerSpeedOnStart } catch { }
try { Initialize-InstallerUi } catch { Write-Log ('Installer UI could not be loaded: ' + $_.Exception.Message) }
Write-Log ('LAN address for other PCs: connect ' + $script:LanIp + ':' + $script:GamePort)
if (Test-SteamCmdBusy) {
    Write-Log 'SteamCMD is still running. Wait for validation to finish before starting the server.'
}

# ---------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------
$ui.BtnCopyLocal.Add_Click({
    $text = 'connect localhost:' + $script:GamePort
    [System.Windows.Clipboard]::SetText($text)
    Write-Log ('Copied: ' + $text)
})
$ui.BtnCopyLan.Add_Click({
    $text = 'connect ' + $script:LanIp + ':' + $script:GamePort
    [System.Windows.Clipboard]::SetText($text)
    Write-Log ('Copied: ' + $text)
})
try { Register-InstallerEvents } catch { Write-Log ('Installer buttons could not be wired: ' + $_.Exception.Message) }

$ui.BtnSave.Add_Click({
    try { [void](Save-SettingsFiles) } catch { Write-Log ('Save failed: ' + $_.Exception.Message) }
})

$ui.BtnStart.Add_Click({
    try { Start-DedicatedServer; Start-PlayerSpeedSyncTimer } catch { Write-Log ('Start failed: ' + $_.Exception.Message) }
})

function Start-PlayerSpeedSyncTimer {
    # After Start/Restart, wait for the server and CounterStrikeSharp to come up, then re-apply the saved player speed.
    $script:SpeedSyncTries = 0
    if ($null -ne $script:SpeedSyncTimer) { $script:SpeedSyncTimer.Stop() }
    $script:SpeedSyncTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:SpeedSyncTimer.Interval = [TimeSpan]::FromSeconds(15)
    $script:SpeedSyncTimer.Add_Tick({
        $script:SpeedSyncTries++
        try {
            if (@(Get-DedicatedServerProcesses).Count -gt 0) {
                $script:SpeedSyncTimer.Stop()
                Sync-PlayerSpeedOnStart
            } elseif ($script:SpeedSyncTries -ge 4) {
                $script:SpeedSyncTimer.Stop()
            }
        } catch { $script:SpeedSyncTimer.Stop() }
    })
    $script:SpeedSyncTimer.Start()
}

$ui.BtnStop.Add_Click({
    try { Stop-DedicatedServer } catch { Write-Log ('Stop failed: ' + $_.Exception.Message) }
})

$ui.BtnRestart.Add_Click({
    try {
        Stop-DedicatedServer
        Start-Sleep -Milliseconds 600
        Start-DedicatedServer
        Start-PlayerSpeedSyncTimer
    } catch { Write-Log ('Restart failed: ' + $_.Exception.Message) }
})

$ui.BtnUpdate.Add_Click({
    try {
        if (@(Get-DedicatedServerProcesses).Count -gt 0) {
            $answer = [System.Windows.MessageBox]::Show(
                "The dedicated server is running. Updating while it runs can fail.`n`nStop the server and update now?",
                'CS2 Server Manager', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { return }
            Stop-DedicatedServer
        }
        Start-BackgroundInstallTask -ActionName 'Install / Update CS2 Server (SteamCMD)' -TaskBlock $script:InstallSteamCmdBlock -TaskArgs (Get-InstallTaskArgs)
        Write-Log 'Updating the CS2 dedicated server in the background. Progress is on the Setup & Installer tab.'
    } catch { Write-Log ('Update failed: ' + $_.Exception.Message) }
})

$ui.BtnOpenFolder.Add_Click({
    try {
        Start-Process -FilePath 'explorer.exe' -ArgumentList $script:RootDir | Out-Null
        Write-Log ('Opened ' + $script:RootDir + '.')
    } catch { Write-Log ('Could not open folder: ' + $_.Exception.Message) }
})

$ui.BtnSwitchMap.Add_Click({
    try { Invoke-LoadSelectedMap } catch { Write-Log ('Load Map failed: ' + $_.Exception.Message) }
})
$ui.BtnRestartMatch.Add_Click({ Invoke-Rcon 'mp_restartgame 1' })
$ui.BtnEndWarmup.Add_Click({ Invoke-Rcon 'mp_warmup_end' })
$ui.BtnKickBots.Add_Click({ Invoke-Rcon 'bot_kick' })
$ui.BtnBotT.Add_Click({ Invoke-Rcon 'bot_add_t' })
$ui.BtnBotCT.Add_Click({ Invoke-Rcon 'bot_add_ct' })
$ui.BtnXray.Add_Click({
    try { Invoke-XrayToggle } catch { Write-Log ('X-Ray toggle failed: ' + $_.Exception.Message) }
})
$ui.BtnSlam.Add_Click({
    try { Invoke-SlamToggle } catch { Write-Log ('SLAM toggle failed: ' + $_.Exception.Message) }
})
$ui.BtnApplyLive.Add_Click({
    $s = Get-SettingsObject
    $ffa = 0; if ($s.freeForAll) { $ffa = 1 }
    $cheats = 0; if ($s.cheats) { $cheats = 1 }
    $armor = 0; if ($s.freeArmor) { $armor = 2 }
    Invoke-Rcon ('bot_quota ' + $s.botCount)
    Invoke-Rcon ('bot_difficulty ' + $s.botDifficulty)
    Invoke-Rcon ('mp_teammates_are_enemies ' + $ffa)
    Invoke-Rcon ('mp_free_armor ' + $armor)
    Invoke-Rcon ('sv_cheats ' + $cheats)
})

$ui.BtnSend.Add_Click({ Send-CustomCommand })
$ui.TxtCommand.Add_KeyDown({
    param($sender, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
        Send-CustomCommand
        $e.Handled = $true
    }
})


$ui.BtnSaveWorkshop.Add_Click({
    try { Save-WorkshopMapEntry } catch { Write-Log ('Save Map failed: ' + $_.Exception.Message) }
})
$ui.BtnRemoveWorkshop.Add_Click({
    try { Remove-WorkshopMapEntry } catch { Write-Log ('Remove failed: ' + $_.Exception.Message) }
})
$ui.BtnScanWorkshop.Add_Click({
    try { Sync-LocalWorkshopMaps } catch { Write-Log ('Scan Steam failed: ' + $_.Exception.Message) }
})
$ui.BtnLoadMap.Add_Click({
    try { Invoke-LoadSelectedMap } catch { Write-Log ('Load Map failed: ' + $_.Exception.Message) }
})
$ui.TxtWorkshopId.Add_KeyDown({
    param($sender, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
        try { Save-WorkshopMapEntry } catch { Write-Log ('Save Map failed: ' + $_.Exception.Message) }
        $e.Handled = $true
    }
})


$ui.BtnPresetStandard.Add_Click({ try { Set-FunPreset 'Standard (All Weapons)' } catch { Write-Log ('Preset failed: ' + $_.Exception.Message) } })
$ui.BtnPresetDeagle.Add_Click({ try { Set-FunPreset 'Desert Eagle Only' } catch { Write-Log ('Preset failed: ' + $_.Exception.Message) } })
$ui.BtnPresetAwp.Add_Click({ try { Set-FunPreset 'AWP Only' } catch { Write-Log ('Preset failed: ' + $_.Exception.Message) } })
$ui.BtnPresetScout.Add_Click({ try { Set-FunPreset 'Flying Scoutsman' } catch { Write-Log ('Preset failed: ' + $_.Exception.Message) } })
$ui.BtnPresetPistols.Add_Click({ try { Set-FunPreset 'Pistols Only' } catch { Write-Log ('Preset failed: ' + $_.Exception.Message) } })
$ui.BtnPresetKnives.Add_Click({ try { Set-FunPreset 'Knives Only' } catch { Write-Log ('Preset failed: ' + $_.Exception.Message) } })
$ui.BtnApplyWeapons.Add_Click({ try { Invoke-ApplyWeaponRules } catch { Write-Log ('Weapon rules failed: ' + $_.Exception.Message) } })
$ui.BtnAllowAllWeapons.Add_Click({
    try {
        foreach ($k in $script:WeaponCategories.Keys) { $ui[$script:WeaponCategories[$k].Control].IsChecked = $true }
        Invoke-ApplyWeaponRules
    } catch { Write-Log ('Allow All failed: ' + $_.Exception.Message) }
})
$ui.BtnApplyGrenades.Add_Click({ try { Invoke-ApplyGrenades } catch { Write-Log ('Grenades failed: ' + $_.Exception.Message) } })
$ui.SldGravity.Add_ValueChanged({ try { Update-GravityReadout } catch { } })
$ui.SldGravity.Add_PreviewMouseLeftButtonUp({
    try {
        if ($script:FunUiLoading) { return }
        $v = [int][Math]::Round([double]$ui.SldGravity.Value)
        if ($v -ne [int]$script:Fun.gravity) { Set-GravityLive -Value $v -Source 'slider' }
    } catch { Write-Log ('Gravity failed: ' + $_.Exception.Message) }
})
$ui.BtnGravMoon.Add_Click({ try { $ui.SldGravity.Value = 200; Set-GravityLive -Value 200 -Source 'moon' } catch { Write-Log ('Gravity failed: ' + $_.Exception.Message) } })
$ui.BtnGravScout.Add_Click({
    try {
        $ui.SldGravity.Value = 230
        $script:Fun.airAccelerate = 477
        $script:Fun.noSpread = 1
        Set-GravityLive -Value 230 -Source 'scoutsman'
        if (@(Get-DedicatedServerProcesses).Count -gt 0) {
            [void](Invoke-RconBatch -Commands @('sv_airaccelerate 477', 'weapon_accuracy_nospread 1') -Label 'Flying Scoutsman gravity')
        }
    } catch { Write-Log ('Gravity failed: ' + $_.Exception.Message) }
})
$ui.BtnGravLow.Add_Click({ try { $ui.SldGravity.Value = 400; Set-GravityLive -Value 400 -Source 'low' } catch { Write-Log ('Gravity failed: ' + $_.Exception.Message) } })
$ui.BtnGravNormal.Add_Click({ try { $ui.SldGravity.Value = 800; Set-GravityLive -Value 800 -Source 'normal' } catch { Write-Log ('Gravity failed: ' + $_.Exception.Message) } })
$ui.BtnApplyGravity.Add_Click({
    try { Set-GravityLive -Value ([int][Math]::Round([double]$ui.SldGravity.Value)) -Source 'apply' } catch { Write-Log ('Gravity failed: ' + $_.Exception.Message) }
})
$ui.SldSpeed.Add_ValueChanged({ try { Update-SpeedReadout } catch { } })
$ui.SldSpeed.Add_PreviewMouseLeftButtonUp({
    try {
        if ($script:FunUiLoading) { return }
        $v = Get-SpeedValue ([double]$ui.SldSpeed.Value)
        if ([Math]::Abs($v - [double]$script:Fun.playerSpeed) -gt 0.001) { Set-PlayerSpeedLive -Value $v -Source 'slider' }
    } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) }
})
$ui.SldSpeed.Add_PreviewKeyUp({
    try {
        if ($script:FunUiLoading) { return }
        $v = Get-SpeedValue ([double]$ui.SldSpeed.Value)
        if ([Math]::Abs($v - [double]$script:Fun.playerSpeed) -gt 0.001) { Set-PlayerSpeedLive -Value $v -Source 'keys' }
    } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) }
})
$ui.BtnSpeedSlow.Add_Click({ try { $ui.SldSpeed.Value = 0.7; Set-PlayerSpeedLive -Value 0.7 -Source 'slow' } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) } })
$ui.BtnSpeedNormal.Add_Click({ try { $ui.SldSpeed.Value = 1.0; Set-PlayerSpeedLive -Value 1.0 -Source 'normal' } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) } })
$ui.BtnSpeedFast.Add_Click({ try { $ui.SldSpeed.Value = 1.5; Set-PlayerSpeedLive -Value 1.5 -Source 'fast' } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) } })
$ui.BtnSpeedTurbo.Add_Click({ try { $ui.SldSpeed.Value = 2.0; Set-PlayerSpeedLive -Value 2.0 -Source 'turbo' } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) } })
$ui.BtnSpeedMax.Add_Click({ try { $ui.SldSpeed.Value = 3.0; Set-PlayerSpeedLive -Value 3.0 -Source 'max' } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) } })
$ui.BtnApplySpeed.Add_Click({
    try { Set-PlayerSpeedLive -Value ([double]$ui.SldSpeed.Value) -Source 'apply' } catch { Write-Log ('Player speed failed: ' + $_.Exception.Message) }
})

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({
    try { Update-StatusBadge } catch { }
    try {
        $nowIp = Get-LanIPv4
        if ($nowIp -and $nowIp -ne $script:LanIp) {
            $script:LanIp = $nowIp
            try { Update-ConnectLabels } catch { $ui.TxtLanConnect.Text = 'Other PCs (LAN): connect ' + $script:LanIp + ':' + $script:GamePort }
        }
    } catch { }
})
$timer.Start()

# Dark title bar (Windows 10 1809+ / Windows 11), even when Windows itself uses light mode
$script:DarkTitleError = ''
try {
    if (-not ('DwmDarkTitle' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DwmDarkTitle {
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    public static int Enable(IntPtr hwnd) {
        int on = 1;
        int hr = DwmSetWindowAttribute(hwnd, 20, ref on, 4);
        if (hr != 0) { hr = DwmSetWindowAttribute(hwnd, 19, ref on, 4); }
        return hr;
    }
}
'@
    }
} catch {
    $script:DarkTitleError = $_.Exception.Message
}
$window.Add_SourceInitialized({
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $window).Handle
        [void][DwmDarkTitle]::Enable($hwnd)
    } catch { }
})

$window.Add_Closed({
    $timer.Stop()
    try { if ($null -ne $script:InstallLogTimer) { $script:InstallLogTimer.Stop() } } catch { }
})

[void]$window.ShowDialog()

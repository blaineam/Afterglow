# What `checkup` puts on the screen: four coloured quarters, a small moving mark, and a log of every
# key and mouse message that reaches the window. Space turns the red quarter white while it is held.
# With -Tone it also plays a tone through the speakers. Windows PowerShell 5.1.
param([Parameter(Mandatory)][string]$Log, [switch]$Tone)
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class Scene : Form, IMessageFilter {
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    readonly StreamWriter log;
    readonly Panel[] quarter = new Panel[4];
    readonly Panel mark = new Panel();

    public static void Run(string path) {
        SetProcessDPIAware();
        Application.Run(new Scene(path));
    }

    Scene(string path) {
        log = new StreamWriter(new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.ReadWrite));
        log.AutoFlush = true;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        Rectangle all = Screen.PrimaryScreen.Bounds;
        Bounds = all;
        TopMost = true;
        Color[] colours = { Color.Red, Color.Lime, Color.Blue, Color.White };
        for (int i = 0; i < 4; i++) {
            quarter[i] = new Panel();
            quarter[i].BackColor = colours[i];
            quarter[i].SetBounds((i % 2) * all.Width / 2, (i / 2) * all.Height / 2, all.Width / 2, all.Height / 2);
            Controls.Add(quarter[i]);
        }
        mark.BackColor = Color.Black;
        mark.SetBounds(0, all.Height / 2 - 8, 16, 16);
        Controls.Add(mark);
        mark.BringToFront();
        Timer timer = new Timer();
        timer.Interval = 15;
        int x = 0;
        timer.Tick += delegate { x = (x + 8) % all.Width; mark.Left = x; };
        timer.Start();
        Application.AddMessageFilter(this);
        Shown += delegate { Activate(); log.WriteLine("ready " + all.Width + " " + all.Height); };
    }

    public bool PreFilterMessage(ref Message m) {
        int w = unchecked((int)(long)m.WParam);
        switch (m.Msg) {
            case 0x100: case 0x104:
                log.WriteLine("down " + w);
                if (w == 32) quarter[0].BackColor = Color.White;
                break;
            case 0x101: case 0x105:
                log.WriteLine("up " + w);
                if (w == 32) quarter[0].BackColor = Color.Red;
                break;
            case 0x102: log.WriteLine("char " + w); break;
            case 0x200: log.WriteLine("move " + Cursor.Position.X + " " + Cursor.Position.Y); break;
            case 0x201: log.WriteLine("down 1001"); break;
            case 0x202: log.WriteLine("up 1001"); break;
            case 0x204: log.WriteLine("down 1002"); break;
            case 0x205: log.WriteLine("up 1002"); break;
            case 0x20A: log.WriteLine("wheel " + (short)((long)m.WParam >> 16)); break;
        }
        return false;
    }
}
'@
if ($Tone) {
    # One second of a 440 Hz tone, looped.
    $rate = 48000
    $wav = New-Object IO.MemoryStream
    $b = New-Object IO.BinaryWriter($wav)
    $b.Write([char[]]'RIFF'); $b.Write([int](36 + $rate * 2)); $b.Write([char[]]'WAVEfmt '); $b.Write([int]16)
    $b.Write([int16]1); $b.Write([int16]1); $b.Write([int]$rate); $b.Write([int]($rate * 2)); $b.Write([int16]2); $b.Write([int16]16)
    $b.Write([char[]]'data'); $b.Write([int]($rate * 2))
    for ($i = 0; $i -lt $rate; $i++) { $b.Write([int16](3000 * [Math]::Sin(2 * [Math]::PI * 440 * $i / $rate))) }
    $wav.Position = 0
    $player = New-Object Media.SoundPlayer($wav)
    try { $player.PlayLooping() } catch { }
}
[Scene]::Run($Log)

{ pkgs
, lib
, config
, ...
}:
let
  cfg = config.modules.shell.fzf;
in
{
  options.modules.shell.fzf = {
    enable = lib.mkEnableOption "fzf - fuzzy finder";
  };

  config = lib.mkIf cfg.enable {
    programs.fzf = {
      enable = true;
      enableFishIntegration = true;
      enableBashIntegration = true;
      catppuccin.enable = true;

      # Use fd for file finding (faster than find)
      defaultCommand = "fd --type f --hidden --follow --exclude .git";
      fileWidget.command = "fd --type f --hidden --follow --exclude .git";
      changeDirWidget.command = "fd --type d --hidden --follow --exclude .git";

      defaultOptions = [
        "--height 40%"
        "--layout=reverse"
        "--border"
        "--inline-info"
      ];

      # Ctrl+T: files, Ctrl+R: history, Alt+C: cd
      fileWidget.options = [
        "--preview 'bat --color=always --style=numbers --line-range=:500 {} 2>/dev/null || cat {}'"
      ];

      historyWidget.options = [
        "--sort"
        "--exact"
      ];

      changeDirWidget.options = [
        "--preview 'eza --tree --color=always {} | head -200'"
      ];
    };

    # Ensure fd is available for fzf
    home.packages = [ pkgs.fd ];
  };
}

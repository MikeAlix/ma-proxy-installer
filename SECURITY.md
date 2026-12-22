# Безопасность

Проект устанавливает и настраивает proxy-сервисы, поэтому сообщения об
уязвимостях и утечках секретов лучше отправлять **приватно**.

- Не создавайте публичный issue с реальными паролями, UUID, private key,
  токенами подписки, URL подписки или содержимым `state.env`.
- Для приватного сообщения используйте GitHub Security Advisories:
  https://github.com/MikeAlix/ma-proxy-installer/security/advisories/new
  (или свяжитесь с владельцем репозитория другим приватным способом).
- При подозрении на утечку немедленно смените токен подписки
  (`--subscription-only --rotate-subscription-token`) и секреты протоколов,
  а также проверьте `/etc/ma-proxy-installer` и `/root/ma-proxy-client`.

Скрипт рассчитан на запуск от `root` в Debian 13. Firewall (nftables),
SSH-hardening и настройка ОС выполняются отдельно на уровне хоста.

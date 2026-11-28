#!/bin/bash
# Connects the bracelet assistant to your Claude subscription. The token is never shown again nor logged.
set -u
OUT=/var/lib/bracelet/claude_oauth_token
echo "=== Connexion de l'assistant a ton abonnement Claude ==="
echo "1) Une adresse va s'afficher : ouvre-la sur ton Mac, connecte-toi, accepte, puis recopie ici le code demande."
echo "2) Un jeton commencant par sk-ant-oat s'affichera : copie-le."
echo
claude setup-token
echo
read -rsp "3) Colle le jeton ici (rien ne s'affiche) puis Entree : " TOKEN; echo
TOKEN=$(printf %s "$TOKEN" | tr -d '[:space:]')
case "$TOKEN" in
  sk-ant-oat*) ;;
  *) echo "Ce n'est pas un jeton d'abonnement (il doit commencer par sk-ant-oat). Rien n'a ete enregistre."; exit 1;;
esac
(umask 077; printf %s "$TOKEN" > "$OUT.tmp") && mv "$OUT.tmp" "$OUT"
unset TOKEN
clear
echo "Jeton enregistre. Test en cours..."
D=$(mktemp -d)
RESULT=$(cd "$D" && HOME="$D" CLAUDE_CONFIG_DIR="$D" CLAUDE_CODE_OAUTH_TOKEN="$(cat $OUT)" timeout 120 claude -p "Reponds seulement: OK" --tools "" --strict-mcp-config --no-session-persistence --model sonnet 2>&1)
rm -rf "$D"
if [ "$(printf %s "$RESULT" | tr -d '[:space:].')" = "OK" ]; then echo "SUCCES : Claude repond avec ton abonnement."; else echo "ECHEC : ${RESULT:0:300}"; fi

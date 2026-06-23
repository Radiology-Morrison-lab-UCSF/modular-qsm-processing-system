#!/bin/bash

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
  echo "Usage: $0"
  echo "Finds and kills processes that are monitoring directories (anything named 'DirectoryCreatedWatcher') run by the current user."
  exit 0
fi

uid=$(id -u)
username=$(id -un)
pids=$(ps aux | grep -i DirectoryCreatedWatcher | grep -v grep | awk -v user="$username" '$1==user {print $2}')

if [ -n "$pids" ]; then
  kill $pids
  echo "Killed DirectoryCreatedWatcher processes: $pids"
else
  echo "No DirectoryCreatedWatcher processes found."
fi

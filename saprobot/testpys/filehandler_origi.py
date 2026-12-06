import os
import shutil
import re
import time
from watchdog.observers import Observer
from watchdog.events import FileSystemEventHandler
from database import DatabaseOperations

class FileHandler(FileSystemEventHandler):
    def __init__(self, source_dir, success_dir, failed_dir, processed_files=None):
        # Fájlok elérési mappája
        self.source_dir = source_dir
        # Sikeresen felismert rendszámok mappája
        self.success_dir = success_dir
        # Sikertelenül felismert rendszámok mappája
        self.failed_dir = failed_dir
        # Sikeresen feldolgozott fájlok
        self.processed_files = processed_files if processed_files is not None else set()

    def on_any_event(self, event):
        if event.is_directory:
            return None
        
        time.sleep(2)

        filepath = event.src_path
        filename = os.path.basename(filepath)

        # Rendszám regex
        match = re.search(r'(?:porta_ki_|teher_be_|porta_be_)([A-Z0-9]+)', filename)
        
        try:
            if match:
                plate_number = match.group(1)
                print(f"A rendszám felismerve: {plate_number}")
                DatabaseOperations().Databasevalidate(plate_number)
                shutil.move(filepath, os.path.join(self.success_dir, filename))
            else:
                print("A fájl átmozgatva a failed mappába.")
                DatabaseOperations().Databasevalidate("Unknown")
                shutil.move(filepath, os.path.join(self.failed_dir, filename))
                print("A fájl átmozgatva a failed mappába.")

            self.processed_files.add(filename)

        except FileNotFoundError:
            print(f"Fájl nem található vagy már áthelyezte: {filename}")
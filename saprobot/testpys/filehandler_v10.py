import os
import shutil
import re
import time
from watchdog.events import FileSystemEventHandler
from database import DatabaseOperations

class FileHandler(FileSystemEventHandler):
    def __init__(self, source_dir, success_dir, failed_dir, no_plate_dir, processed_files=None):
        self.source_dir = source_dir
        self.success_dir = success_dir
        self.failed_dir = failed_dir
        self.no_plate_dir = no_plate_dir
        self.processed_files = processed_files if processed_files is not None else set()
        self.last_processed_time = {}

    def on_created(self, event):
        if event.is_directory:
            return
        
        time.sleep(2)

        filepath = event.src_path
        filename = os.path.basename(filepath)

        current_time = time.time()
        if filename in self.last_processed_time:
            elapsed_time = current_time - self.last_processed_time[filename]
            if elapsed_time < 5:
                print(f"A fájl már feldolgozásra került: {filename}")
                return

        match = re.search(r'(?:porta_ki_|teher_be_|porta_be_)([A-Z0-9]+)', filename)

        try:
            if match:
                plate_number = match.group(1)
                print(f"A rendszám felismerve: {plate_number}")
                result = DatabaseOperations().Databasevalidate(plate_number)

                if result:
                    shutil.move(filepath, os.path.join(self.success_dir, filename))
                    print(f"A fájl áthelyezve a success mappába: {filename}")
                else:
                    shutil.move(filepath, os.path.join(self.failed_dir, filename))
                    print(f"A fájl áthelyezve a failed mappába: {filename}")
            else:
                print("Nem sikerült rendszámot felismerni a fájlnévből.")
                shutil.move(filepath, os.path.join(self.no_plate_dir, filename))
                print(f"A fájl áthelyezve a no_plate mappába: {filename}")

            self.processed_files.add(filename)
            self.last_processed_time[filename] = current_time

        except FileNotFoundError:
            print("----")
            print(f"Fájl nem található vagy már áthelyezte: {filename}")
            print("----")

        print("---- Következő -----")